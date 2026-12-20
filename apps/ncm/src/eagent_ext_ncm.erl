-module(eagent_ext_ncm).
-behaviour(eagent_ext).
-export([extension/0, tool/2]).

%% NCM, a small local German-English model, as an extension of eAgent's core (eagent_ext):
%% the translate_de_en tool and the NCM API. A release without the ncm app has neither.
extension() ->
    #{tools => [{translate_de_en, schema(), {?MODULE, tool}}],
      %% it only translates, and reaches no person
      public_tools => [<<"translate_de_en">>],
      v1_paths => [{<<"ncm">>, <<"/api/ncm">>}],
      routes => [{"/api/ncm",                ncm_handler, []},
                 {"/api/ncm/:task",          ncm_handler, []},
                 {"/api/ncm/:task/:action",  ncm_handler, []}]}.

%% In the caller: the model takes seconds per call.
tool(translate_de_en, Args) when is_map(Args) -> ncm:translate(Args);
tool(translate_de_en, _) -> {error, <<"translate_de_en needs {\"text\": \"German text\"}">>}.

schema() ->
    #{<<"name">> => <<"translate_de_en">>,
      <<"description">> => <<"Translate German text to English with a small local model (NCM, about 1 s per batch of sentences). Use it for German documents, messages or labels; long text is translated sentence by sentence.">>,
      <<"parameters">> => #{
          <<"type">> => <<"object">>,
          <<"properties">> => #{
              <<"text">> => #{<<"type">> => <<"string">>, <<"description">> => <<"German text">>}
          },
          <<"required">> => [<<"text">>]
      }}.
