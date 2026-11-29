%% eagent_averato.erl — an instance as a chat in the Averato Messenger
%% (averato.com): its owner writes to it from their phone, and hears its
%% answers and its notifications there.
%%
%% The messenger runs in the phone's browser and calls eagent directly
%% (averato_handler: /averato-agent/v1/agents/:instance). This module keeps:
%%   keys           one per person and instance, made by the instance's owner
%%                  (create_key/3: the key is shown once; only its SHA-256 is
%%                  kept), revocable; a key reaches its instance only
%%   conversations  per key and messenger conversation: the message ids seen
%%                  (a retried message is processed once) and the replies,
%%                  numbered, which the phone fetches after a cursor; kept 30
%%                  days
%%   pairings       an agent on its owner's own computer (the messenger's
%%                  protocol version 2, AGENT_PEER_PROTOCOL.md): the pairing
%%                  code the phone shows is a secret K (pair/4). The key for
%%                  the instance is derived from K (key_for/1), so the
%%                  companion that carries the WebRTC data channel
%%                  (tools/peer) calls the version 1 API on its behalf; K is
%%                  kept for that companion (pairings/0), never shown again
%%   notifications  the instance's alert.opened and approval.requested events
%%                  (eagent_events) as a reply in each key's latest
%%                  conversation, for keys that want them; one per key and
%%                  event type in 5 minutes
%%
%% Kept like eagent's other tables (ets_snapshot).
-module(eagent_averato).
-behaviour(gen_server).

-export([start_link/0, create_key/3, revoke_key/2, keys/1, check_key/2,
         pair/4, pairings/0, parse_code/1, key_for/1,
         seen/3, add_reply/3, replies/4, last_seq/2, event/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(KEYS, eagent_averato_keys).        %% {Hash, #{id, instance, person, notify, created_at}}
-define(CONVS, eagent_averato_convs).      %% {{KeyId, Conv}, #{seen, replies, seq, at}}
-define(KEEP_MS, 30 * 86_400_000).
-define(MAX_SEEN, 500).
-define(MAX_REPLIES, 1000).
-define(MAX_TEXT, 32_000).
-define(COOLDOWN_MS, 5 * 60_000).
-define(SAVE_MS, 30_000).
-define(SWEEP_MS, 3_600_000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% -- keys ---------------------------------------------------------------------------

%% A new key for Instance: {ok, Key, Info}. Key is shown to the owner once.
-spec create_key(binary(), binary(), boolean()) -> {ok, binary(), map()}.
create_key(Instance, Person, Notify) ->
    gen_server:call(?MODULE, {create_key, Instance, Person, Notify}).

-spec revoke_key(binary(), binary()) -> ok | {error, not_found}.
revoke_key(Instance, KeyId) -> gen_server:call(?MODULE, {revoke, Instance, KeyId}).

%% Instance's keys, without the keys themselves (nor a pairing's secret).
-spec keys(binary()) -> [map()].
keys(Instance) ->
    [maps:without([hash, secret], K) || {_, #{instance := I} = K} <- tab(?KEYS), I =:= Instance].

%% Pair Instance with a phone, from the pairing code it shows
%% ("AV2-XXXX-..."): {ok, Info} (the same pairing again: its existing one) |
%% {error, bad_code}.
-spec pair(binary(), binary(), binary(), boolean()) -> {ok, map()} | {error, bad_code}.
pair(Instance, Code, Person, Notify) ->
    case parse_code(Code) of
        {ok, K} -> gen_server:call(?MODULE, {pair, Instance, K, Person, Notify});
        error -> {error, bad_code}
    end.

%% Every pairing, with its secret, for the companion: [#{id, instance, secret}]
%% (secret: K, base64url).
-spec pairings() -> [map()].
pairings() ->
    [#{id => Id, instance => I, secret => base64:encode(S, #{mode => urlsafe, padding => false})}
     || {_, #{id := Id, instance := I, secret := S}} <- tab(?KEYS)].

%% The pairing code's secret: "AV2-" and 16 bytes in base32 (26 characters, in
%% groups of 4 with "-"); spaces and dashes are ignored, case too.
-spec parse_code(binary()) -> {ok, binary()} | error.
parse_code(Code) when is_binary(Code) ->
    Up = string:uppercase(re:replace(Code, <<"^\\s*AV2[-\\s]*">>, <<>>, [caseless, {return, binary}])),
    B32 = << <<C>> || <<C>> <= Up, C =/= $-, C =/= $\s >>,
    case byte_size(B32) of
        26 ->
            try
                Bits = << <<(b32(C)):5>> || <<C>> <= B32 >>,
                <<K:16/binary, _/bitstring>> = Bits,
                {ok, K}
            catch _:_ -> error
            end;
        _ -> error
    end;
parse_code(_) -> error.

b32(C) when C >= $A, C =< $Z -> C - $A;
b32(C) when C >= $2, C =< $7 -> C - $2 + 26.

%% The instance's key for a pairing: derived from K, so the companion (which
%% knows K) can use it, and only its hash is kept here.
-spec key_for(binary()) -> binary().
key_for(K) ->
    <<"ak_", (binary:encode_hex(crypto:mac(hmac, sha256, K, <<"eagent-averato-key">>), lowercase))/binary>>.

%% The key's record if Key is one of Instance's: {ok, Info} | error.
-spec check_key(binary(), binary()) -> {ok, map()} | error.
check_key(Instance, Key) when is_binary(Key), byte_size(Key) >= 16 ->
    case catch ets:lookup(?KEYS, hash(Key)) of
        [{_, #{instance := Instance} = K}] -> {ok, K};
        _ -> error
    end;
check_key(_, _) -> error.

%% -- conversations -----------------------------------------------------------------

%% Note MsgId in the conversation: new (first time) | seen (a retry).
-spec seen(binary(), binary(), binary()) -> new | seen.
seen(KeyId, Conv, MsgId) -> gen_server:call(?MODULE, {seen, KeyId, Conv, MsgId}).

%% Add a reply to the conversation: its reply map.
-spec add_reply(binary(), binary(), binary()) -> map().
add_reply(KeyId, Conv, Text) -> gen_server:call(?MODULE, {reply, KeyId, Conv, Text}).

%% The replies after Cursor (a sequence number, or undefined: from the
%% start), oldest first, at most Limit: {Replies, NewCursor}.
-spec replies(binary(), binary(), integer() | undefined, pos_integer()) -> {[map()], integer()}.
replies(KeyId, Conv, Cursor, Limit) ->
    case catch ets:lookup(?CONVS, {KeyId, Conv}) of
        [{_, #{replies := Rs}}] ->
            After = [R || #{seq := S} = R <- lists:reverse(Rs), Cursor =:= undefined orelse S > Cursor],
            Page = lists:sublist(After, Limit),
            {[maps:with([id, text, at], R) || R <- Page],
             case Page of [] -> case Cursor of undefined -> 0; C -> C end; _ -> maps:get(seq, lists:last(Page)) end};
        _ -> {[], case Cursor of undefined -> 0; C -> C end}
    end.

%% The conversation's last reply number (0: none yet).
-spec last_seq(binary(), binary()) -> non_neg_integer().
last_seq(KeyId, Conv) ->
    case catch ets:lookup(?CONVS, {KeyId, Conv}) of
        [{_, #{seq := S}}] -> S;
        _ -> 0
    end.

%% -- notifications -------------------------------------------------------------------

%% An event happened (eagent_events): tell the instance's keys that want it.
-spec event(map()) -> ok.
event(#{type := T} = E) when T =:= <<"alert.opened">>; T =:= <<"approval.requested">> ->
    case whereis(?MODULE) of
        undefined -> ok;
        _ -> gen_server:cast(?MODULE, {event, E})
    end;
event(_) -> ok.

%% -- the process ------------------------------------------------------------------------

init([]) ->
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    [_ = ets_snapshot:restore(T, Dir, fun() -> ets:new(T, [named_table, protected, set, {read_concurrency, true}]) end)
     || T <- [?KEYS, ?CONVS]],
    %% the requests per key and minute (averato_handler counts them here)
    averato_rate = ets:new(averato_rate, [named_table, public, set, {write_concurrency, true}]),
    erlang:send_after(?SAVE_MS, self(), save),
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, #{dir => Dir, dirty => false, last => #{}}}.

handle_call({create_key, I, Person, Notify}, _From, S) ->
    Key = <<"ak_", (binary:encode_hex(crypto:strong_rand_bytes(24), lowercase))/binary>>,
    Info = #{id => <<"avk_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
             instance => I, person => Person, notify => Notify, created_at => now_ms()},
    ets:insert(?KEYS, {hash(Key), Info#{hash => hash(Key)}}),
    {reply, {ok, Key, Info}, dirty(S)};
handle_call({pair, I, K, Person, Notify}, _From, S) ->
    Key = key_for(K),
    case ets:lookup(?KEYS, hash(Key)) of
        [{_, #{instance := I} = Info}] -> {reply, {ok, maps:without([hash, secret], Info)}, S};
        [{_, _}] -> {reply, {error, bad_code}, S};          %% this code is another instance's
        [] ->
            Info = #{id => <<"avp_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
                     instance => I, person => Person, notify => Notify, created_at => now_ms(), kind => peer},
            ets:insert(?KEYS, {hash(Key), Info#{hash => hash(Key), secret => K}}),
            {reply, {ok, Info}, dirty(S)}
    end;
handle_call({revoke, I, KeyId}, _From, S) ->
    case [H || {H, #{id := Id, instance := In}} <- ets:tab2list(?KEYS), Id =:= KeyId, In =:= I] of
        [H] ->
            ets:delete(?KEYS, H),
            [ets:delete(?CONVS, K) || {{Kid, _} = K, _} <- ets:tab2list(?CONVS), Kid =:= KeyId],
            {reply, ok, dirty(S)};
        [] -> {reply, {error, not_found}, S}
    end;
handle_call({seen, KeyId, Conv, MsgId}, _From, S) ->
    C = conv(KeyId, Conv),
    Seen = maps:get(seen, C),
    case lists:member(MsgId, Seen) of
        true -> {reply, seen, S};
        false ->
            ets:insert(?CONVS, {{KeyId, Conv}, C#{seen := lists:sublist([MsgId | Seen], ?MAX_SEEN), at := now_ms()}}),
            {reply, new, dirty(S)}
    end;
handle_call({reply, KeyId, Conv, Text}, _From, S) ->
    {R, S1} = put_reply(KeyId, Conv, Text, S),
    {reply, R, S1};
handle_call(_, _From, S) -> {reply, {error, unknown}, S}.

handle_cast({event, #{type := T, instance := I} = E}, #{last := Last} = S) ->
    Now = now_ms(),
    Keys = [K || {_, #{instance := In, notify := true} = K} <- ets:tab2list(?KEYS), In =:= I],
    S1 = lists:foldl(fun(#{id := KeyId}, Acc = #{last := L}) ->
                 case {Now - maps:get({KeyId, T}, L, 0) >= ?COOLDOWN_MS, latest_conv(KeyId)} of
                     {true, {ok, Conv}} ->
                         {_, Acc1} = put_reply(KeyId, Conv, notice(E), Acc),
                         Acc1#{last := (maps:get(last, Acc1))#{{KeyId, T} => Now}};
                     _ -> Acc
                 end
             end, S#{last := Last}, Keys),
    {noreply, S1};
handle_cast(_, S) -> {noreply, S}.

handle_info(save, S) ->
    erlang:send_after(?SAVE_MS, self(), save),
    {noreply, save(S)};
handle_info(sweep, S) ->
    erlang:send_after(?SWEEP_MS, self(), sweep),
    Cut = now_ms() - ?KEEP_MS,
    Old = [K || {K, #{at := At}} <- ets:tab2list(?CONVS), At < Cut],
    [ets:delete(?CONVS, K) || K <- Old],
    {noreply, case Old of [] -> S; _ -> dirty(S) end};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) -> _ = save(S), ok.

%% -- helpers ------------------------------------------------------------------------------

put_reply(KeyId, Conv, Text, S) ->
    C = #{seq := Seq0, replies := Rs} = conv(KeyId, Conv),
    Seq = Seq0 + 1,
    R = #{id => <<"r-", (integer_to_binary(Seq))/binary>>, seq => Seq, text => clip(Text),
          at => list_to_binary(calendar:system_time_to_rfc3339(now_ms(), [{unit, millisecond}, {offset, "Z"}]))},
    ets:insert(?CONVS, {{KeyId, Conv}, C#{seq := Seq, replies := lists:sublist([R | Rs], ?MAX_REPLIES), at := now_ms()}}),
    {R, dirty(S)}.

conv(KeyId, Conv) ->
    case ets:lookup(?CONVS, {KeyId, Conv}) of
        [{_, C}] -> C;
        [] -> #{seen => [], replies => [], seq => 0, at => now_ms()}
    end.

latest_conv(KeyId) ->
    case lists:sort([{At, Conv} || {{K, Conv}, #{at := At}} <- ets:tab2list(?CONVS), K =:= KeyId]) of
        [] -> none;
        L -> {ok, element(2, lists:last(L))}
    end.

%% A notification's text: the same words as the owner's mail (eagent_notify).
notice(E) ->
    {Subject, Body} = eagent_notify:message(E, #{dashboard => dashboard()}),
    iolist_to_binary([Subject, <<"\n\n">>, Body]).

dashboard() ->
    case os:getenv("EAGENT_DASHBOARD_URL") of
        U when is_list(U), U =/= "" -> list_to_binary(U);
        _ -> <<"the eagent dashboard">>
    end.

clip(T) when is_binary(T), byte_size(T) > ?MAX_TEXT -> <<(binary:part(T, 0, ?MAX_TEXT - 3))/binary, "...">>;
clip(T) when is_binary(T) -> T;
clip(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

hash(Key) -> crypto:hash(sha256, Key).

tab(T) -> try ets:tab2list(T) catch _:_ -> [] end.

dirty(S) -> S#{dirty := true}.

save(#{dirty := false} = S) -> S;
save(#{dir := Dir} = S) -> _ = ets_snapshot:save([?KEYS, ?CONVS], Dir), S#{dirty := false}.

now_ms() -> erlang:system_time(millisecond).
