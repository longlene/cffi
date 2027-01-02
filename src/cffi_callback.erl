%% cffi_callback.erl — C→Erlang callback support via libffi closures.
%%
%% Usage:
%%
%%   %% Create a callback: C sees a (int32, int32) -> int32 function pointer.
%%   {ok, Cb} = cffi_callback:new(int32, [pointer, pointer],
%%       fun(A, B) ->
%%           VA = cffi:read(A, int32),
%%           VB = cffi:read(B, int32),
%%           if VA < VB -> -1; VA > VB -> 1; true -> 0 end
%%       end),
%%
%%   FuncPtr = cffi_callback:func_ptr(Cb),
%%
%%   cffi:call(Lib, "qsort", void, [
%%       {pointer, ArrayPtr},
%%       {int32,   Count},
%%       {int32,   ElemSize},
%%       {pointer, FuncPtr}
%%   ]),
%%
%%   cffi_callback:free(Cb).
%%
%% Notes:
%%   - One server process runs Fun, so calls from several C threads are
%%     answered one at a time.
%%   - The server process is linked to the calling process.
%%   - Errors in Fun default to returning 0; the call continues.
%%   - After free/1 (or once the server has died) the closure still exists
%%     but returns 0 at once. It is released when CbHandle and FuncPtr are
%%     both garbage; C must not call it after that.
%%   - Fun must not make a C call that calls back into the same closure
%%     (the server is busy running Fun and would never answer).

-module(cffi_callback).

-export([new/3, func_ptr/1, free/1]).

-opaque callback() :: {CbHandle :: reference(), FuncPtr :: reference(), ServerPid :: pid()}.
-export_type([callback/0]).

%% -------------------------------------------------------------------------
%% API
%% -------------------------------------------------------------------------

%% new(RetType, ArgTypes, Fun) -> {ok, callback()} | {error, Reason}
%%
%% RetType  : type atom for the C return type
%% ArgTypes : list of type atoms for the C argument types
%% Fun      : fun/N where N = length(ArgTypes); receives Erlang-marshaled args
-spec new(atom(), [atom()], function()) -> {ok, callback()} | {error, term()}.
new(RetType, ArgTypes, Fun) when is_function(Fun, length(ArgTypes)) ->
    Parent = self(),
    %% Spawn a linked server; link ensures it dies when the caller dies.
    ServerPid = spawn_link(fun() -> server_init(Fun, Parent) end),
    case cffi_nif:callback_new(RetType, ArgTypes, ServerPid) of
        {ok, {CbHandle, FuncPtr}} ->
            {ok, {CbHandle, FuncPtr, ServerPid}};
        {error, _} = Err ->
            exit(ServerPid, kill),
            Err
    end;
new(_RetType, ArgTypes, Fun) ->
    error({cffi, {bad_arity, length(ArgTypes), Fun}}).

%% func_ptr(Cb) -> cffi_ptr()
%% Extract the function pointer resource for passing to C via cffi:call/4.
-spec func_ptr(callback()) -> reference().
func_ptr({_Handle, FuncPtr, _Pid}) -> FuncPtr.

%% free(Cb) -> ok
%% Stop the server process and release the closure.
%% The underlying C resource is GC'd when both CbHandle and FuncPtr go away.
-spec free(callback()) -> ok.
free({_Handle, _FuncPtr, ServerPid}) ->
    ServerPid ! stop,
    ok.

%% -------------------------------------------------------------------------
%% Internal: callback server process
%%
%% Receives  : {cffi_callback, Call, ArgList}
%% Replies   : cffi_nif:callback_return(Call, RetVal)  (unblocks C trampoline)
%% -------------------------------------------------------------------------

server_init(Fun, _Parent) ->
    server_loop(Fun).

server_loop(Fun) ->
    receive
        {cffi_callback, Call, Args} ->
            Ret = try
                erlang:apply(Fun, Args)
            catch
                Class:Reason ->
                    logger:warning("cffi_callback: Fun raised ~p:~p, returning 0",
                                   [Class, Reason]),
                    0
            end,
            case cffi_nif:callback_return(Call, Ret) of
                ok -> ok;
                {error, Why} ->
                    logger:warning("cffi_callback: bad return value ~p (~p), "
                                   "returning 0", [Ret, Why])
            end,
            server_loop(Fun);
        stop ->
            ok
    end.
