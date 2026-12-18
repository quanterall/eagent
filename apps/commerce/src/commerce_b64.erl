%% commerce_b64.erl — base64 as the protocols write it: base64url without
%% padding (JWS, SD-JWT, MPP), and standard base64 (x402's headers).
-module(commerce_b64).
-export([url/1, unurl/1, std/1, unstd/1]).

-spec url(iodata()) -> binary().
url(Data) -> base64:encode(iolist_to_binary(Data), #{mode => urlsafe, padding => false}).

%% Padded or not, as senders differ.
-spec unurl(binary()) -> binary().
unurl(B) -> base64:decode(B, #{mode => urlsafe, padding => false}).

-spec std(iodata()) -> binary().
std(Data) -> base64:encode(iolist_to_binary(Data)).

-spec unstd(binary()) -> binary().
unstd(B) -> base64:decode(B).
