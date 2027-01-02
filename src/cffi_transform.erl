%% cffi_transform.erl — Compile-time parse transform for cffi bindings.
%%
%% Usage: add to your module:
%%
%%   -module(my_lib).
%%   -compile({parse_transform, cffi_transform}).
%%
%%   -cffi_lib("libm.so.6").
%%   -cffi_fun({sqrt,  double,  [double]}).
%%   -cffi_fun({pow,   double,  [double, double]}).
%%   -cffi_fun({floor, double,  [double]}).
%%
%% The transform generates:
%%
%%   (1) A private '$cffi_lib$'/0 function that loads the library lazily
%%       and keeps it in persistent_term.
%%
%%   (2) A private '$cffi_fn$'/5 that binds each function (cffi:bind/5) on
%%       its first call and keeps the bound function in persistent_term.
%%
%%   (3) One public wrapper function per -cffi_fun:
%%         sqrt(Arg0) ->
%%             case cffi:call_fn('$cffi_fn$'(...), [Arg0]) of
%%                 {ok, R} -> R;
%%                 {error, E} -> error(E)
%%             end.
%%
%%   (4) An -export attribute covering all generated functions.
%%
%% Attribute formats:
%%
%%   -cffi_lib(LibPath).
%%     LibPath : string, e.g. "libm.so.6"
%%
%%   -cffi_fun({FuncName, RetType, [ArgType]}).
%%     FuncName : atom — used as both Erlang name and C symbol
%%     RetType  : any cffi type spec (void | int32 | {ptr, T} | my_struct ...)
%%     [ArgType]: list of type specs
%%
%%   -cffi_fun({{ErlName, "c_name"}, RetType, [ArgType]}).
%%     ErlName  : atom for the Erlang function
%%     "c_name" : C symbol to look up via dlsym
%%
%%   -cffi_fun({Name, RetType, [ArgType], Opts}).
%%     Opts     : cffi:bind/5 options, e.g. [{scheduler, dirty_io}]
%%
%% Registered types (structs, enums, typedefs) must be defined before the
%% first call, not at compile time.

-module(cffi_transform).
-export([parse_transform/2]).

parse_transform(Forms, _Opts) ->
    LibPath  = find_attr(cffi_lib, Forms),
    FunSpecs = find_all_attr(cffi_fun, Forms),

    case LibPath =:= undefined andalso FunSpecs =:= [] of
        true  -> Forms;  %% nothing to do
        false -> transform(Forms, LibPath, FunSpecs)
    end.

transform(Forms, LibPath, RawSpecs) ->
    ModName = find_module(Forms),
    Specs   = [parse_fun_spec(S) || S <- RawSpecs],

    %% Validate
    case LibPath =:= undefined andalso Specs =/= [] of
        true  -> error({cffi_transform, missing_cffi_lib, ModName});
        false -> ok
    end,

    %% Strip cffi_* module attributes
    Clean = [F || F <- Forms, not is_cffi_attr(F)],

    %% Generate new forms, each at the line of the attribute it comes from
    LibLine = attr_line(cffi_lib, Forms),
    Generated = case Specs of
        [] -> [];
        _  -> [form(export_text(Specs), LibLine),
               form(lib_loader_text(ModName, LibPath), LibLine),
               form(fn_binder_text(ModName), LibLine)] ++
              [form(wrapper_text(S), Line) || {Line, S} <- Specs]
    end,

    insert_before_funs(Clean, Generated).

%% -------------------------------------------------------------------------
%% Attribute extraction
%% -------------------------------------------------------------------------

find_module(Forms) ->
    case [M || {attribute, _, module, M} <- Forms] of
        [M | _] -> M;
        []      -> undefined
    end.

find_attr(Name, Forms) ->
    case [V || {attribute, _, N, V} <- Forms, N =:= Name] of
        [V | _] -> V;
        []      -> undefined
    end.

attr_line(Name, Forms) ->
    case [A || {attribute, A, N, _} <- Forms, N =:= Name] of
        [A | _] -> erl_anno:line(A);
        []      -> 0
    end.

%% Each spec with the line of its attribute.
find_all_attr(Name, Forms) ->
    [{erl_anno:line(A), V} || {attribute, A, N, V} <- Forms, N =:= Name].

is_cffi_attr({attribute, _, cffi_lib, _}) -> true;
is_cffi_attr({attribute, _, cffi_fun, _}) -> true;
is_cffi_attr(_) -> false.

%% -------------------------------------------------------------------------
%% Fun spec parsing
%%
%% Returns {Line, {ErlName, CName, RetType, ArgTypes, Opts}}
%% -------------------------------------------------------------------------

parse_fun_spec({Line, {Name, Ret, Args}}) ->
    parse_fun_spec({Line, {Name, Ret, Args, []}});
parse_fun_spec({Line, {Name, Ret, Args, Opts}})
  when is_atom(Name), is_list(Args), is_list(Opts) ->
    {Line, {Name, atom_to_list(Name), Ret, Args, Opts}};
parse_fun_spec({Line, {{ErlName, CName}, Ret, Args, Opts}})
  when is_atom(ErlName), is_list(CName), is_list(Args), is_list(Opts) ->
    {Line, {ErlName, CName, Ret, Args, Opts}};
parse_fun_spec({Line, Bad}) ->
    error({cffi_transform, {bad_cffi_fun, Line, Bad}}).

%% -------------------------------------------------------------------------
%% Code generation: source text, parsed at the attribute's line
%% -------------------------------------------------------------------------

%% The text goes on one line, so everything in the form is at Line.
form(Text, Line) ->
    OneLine = [case C of $\n -> $\s; _ -> C end || C <- lists:flatten(Text)],
    {ok, Tokens, _} = erl_scan:string(OneLine, Line),
    {ok, Form} = erl_parse:parse_form(Tokens),
    Form.

export_text(Specs) ->
    Exports = [io_lib:format("~w/~w", [ErlName, length(Args)])
               || {_, {ErlName, _, _, Args, _}} <- Specs],
    ["-export([", lists:join(", ", Exports), "])."].

lib_loader_text(ModName, LibPath) ->
    io_lib:format(
        "'$cffi_lib$'() ->\n"
        "    case persistent_term:get({cffi_lib, ~w}, undefined) of\n"
        "        undefined ->\n"
        "            {ok, Lib} = cffi:load(~w),\n"
        "            persistent_term:put({cffi_lib, ~w}, Lib),\n"
        "            Lib;\n"
        "        Lib -> Lib\n"
        "    end.", [ModName, LibPath, ModName]).

fn_binder_text(ModName) ->
    io_lib:format(
        "'$cffi_fn$'(Key, CName, Ret, Args, Opts) ->\n"
        "    case persistent_term:get({cffi_fn, ~w, Key}, undefined) of\n"
        "        undefined ->\n"
        "            case cffi:bind('$cffi_lib$'(), CName, Ret, Args, Opts) of\n"
        "                {ok, Fn} -> persistent_term:put({cffi_fn, ~w, Key}, Fn), Fn;\n"
        "                {error, E} -> erlang:error(E)\n"
        "            end;\n"
        "        Fn -> Fn\n"
        "    end.", [ModName, ModName]).

%% The key changes with the spec, so a reloaded module with a new
%% signature binds afresh.
wrapper_text({ErlName, CName, Ret, Args, Opts} = Spec) ->
    Vars = ["Arg" ++ integer_to_list(I) || I <- lists:seq(0, length(Args) - 1)],
    VarList = lists:join(", ", Vars),
    Key = {ErlName, erlang:phash2(Spec)},
    io_lib:format(
        "~w(~s) ->\n"
        "    case cffi:call_fn('$cffi_fn$'(~w, ~w, ~w, ~w, ~w), [~s]) of\n"
        "        {ok, R} -> R;\n"
        "        {error, E} -> erlang:error(E)\n"
        "    end.", [ErlName, VarList, Key, CName, Ret, Args, Opts, VarList]).

%% -------------------------------------------------------------------------
%% Insert generated forms before the first function definition
%% -------------------------------------------------------------------------

insert_before_funs(Forms, NewForms) ->
    {Before, After} =
        lists:splitwith(fun(F) -> element(1, F) =/= function end, Forms),
    Before ++ NewForms ++ After.
