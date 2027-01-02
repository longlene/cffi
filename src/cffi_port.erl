%% cffi_port.erl — Port-safe CFFI: C code runs in a separate OS process.
%%
%% API mirrors cffi.erl. Use this when safety > speed:
%% a crash in the C library kills the port process, not the BEAM VM.
%%
%% Quick start:
%%
%%   {ok, Lib} = cffi_port:load("libm.so.6"),
%%   {ok, 2.0} = cffi_port:call(Lib, "sqrt", double, [{double, 4.0}]),
%%
%%   Ptr = cffi_port:alloc(Lib, 16),
%%   ok  = cffi_port:write(Ptr, int32, 42),
%%   42  = cffi_port:read(Ptr, int32),
%%   ok  = cffi_port:free(Ptr).
%%
%% Key differences from cffi.erl:
%%   - alloc/2 takes the Lib handle (to know which port process to use)
%%   - Pointers are {port_ptr, Pid, Addr} — opaque, not NIF resources, and
%%     must be freed by hand (a struct returned by value too)
%%   - Library handles are {port_lib, Pid, Handle} tuples
%%   - One OS process per cffi_port:load/1 call (isolated per library)
%%   - If the port crashes: call returns {error, port_crashed}, memory
%%     functions raise {cffi, port_crashed}
%%   - The port process stops when the process that called load/1 exits
%%   - Pointers are not bounds-checked: a bad one crashes the port process,
%%     not the VM
%%
%% Type resolution (enum/typedef/struct) is handled the same as cffi.erl
%% via cffi_type.

-module(cffi_port).
-behaviour(gen_server).

%% Public API
-export([
    load/1, close/1,
    lib_pid/1, lib_port/1,
    call/3, call/4, call_va/5,
    bind/4, bind/5, call_fn/2,
    alloc/2, alloc_type/2, alloc_type/3, alloc_struct/2,
    free/1,
    read/2, write/3,
    read_bytes/2, write_bytes/2,
    ptr_add/2, null/1, is_null/1,
    field_ptr/3,
    struct_read/3, struct_write/4,
    struct_to_map/2, map_to_struct/3,
    array_ptr/3, array_read/3, array_write/4,
    with_alloc/3, with_alloc/4
]).

%% gen_server
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-export_type([port_lib/0, port_ptr/0, port_fn/0]).

%% -------------------------------------------------------------------------
%% Wire protocol constants (must match cffi_port.c)
%% -------------------------------------------------------------------------

-define(OP_LOAD_LIB,    1).
-define(OP_CALL,        2).
-define(OP_ALLOC,       3).
-define(OP_FREE,        4).
-define(OP_READ,        5).
-define(OP_WRITE,       6).
-define(OP_READ_BYTES,  7).
-define(OP_WRITE_BYTES, 8).
-define(OP_CALL_VA,     9).

-define(PT_VOID,    0).
-define(PT_INT8,    1).
-define(PT_UINT8,   2).
-define(PT_INT16,   3).
-define(PT_UINT16,  4).
-define(PT_INT32,   5).
-define(PT_UINT32,  6).
-define(PT_INT64,   7).
-define(PT_UINT64,  8).
-define(PT_FLOAT,   9).
-define(PT_DOUBLE,  10).
-define(PT_POINTER, 11).
-define(PT_STRING,  12).
-define(PT_BOOL,    13).
-define(PT_STRUCT,  14).

-define(STATUS_OK,  0).
-define(STATUS_ERR, 1).

%% -------------------------------------------------------------------------
%% State
%% -------------------------------------------------------------------------

%% How a response is decoded: it depends on the request, not on its length.
-type resp_kind() :: empty | handle | typed | raw_bytes.

-record(state, {
    port    :: port(),
    seq     :: non_neg_integer(),
    %% The request the port is working on
    waiting :: undefined | {gen_server:from(), resp_kind()},
    %% Requests waiting for the port, oldest first
    queue   :: queue:queue({gen_server:from(), iodata(), resp_kind()})
}).

-type port_lib() :: {port_lib, pid(), non_neg_integer()}.
-type port_ptr() :: {port_ptr, pid(), non_neg_integer()}.
-opaque port_fn() :: {cffi_port_fn, port_lib(), string(), term(), [term()],
                      integer()}.

%% -------------------------------------------------------------------------
%% Public API
%% -------------------------------------------------------------------------

%% load/1 — starts a dedicated port process for this library.
-spec load(string() | binary()) -> {ok, port_lib()} | {error, term()}.
load(Path) ->
    case gen_server:start(?MODULE, [self()], []) of
        {ok, Pid} ->
            case request(Pid, encode_request(Pid, {load_lib, to_list(Path)}), 30000) of
                {ok, Handle} -> {ok, {port_lib, Pid, Handle}};
                {error, _} = Err -> gen_server:stop(Pid), Err
            end;
        {error, _} = Err -> Err
    end.

%% close/1 — stop the gen_server (and the port subprocess).
-spec close(port_lib()) -> ok.
close({port_lib, Pid, _}) ->
    gen_server:stop(Pid).

%% lib_pid/1, lib_port/1 — introspection helpers (mainly for tests).
-spec lib_pid(port_lib()) -> pid().
lib_pid({port_lib, Pid, _}) -> Pid.

-spec lib_port(port_lib()) -> port().
lib_port({port_lib, Pid, _}) ->
    gen_server:call(Pid, get_port, 5000).

-spec call(port_lib(), string() | binary(), term()) ->
    {ok, term()} | {error, term()}.
call(Lib, Func, RetType) ->
    call(Lib, Func, RetType, []).

%% A struct type passes the struct by value: as an argument a map of
%% fields, a port_ptr to the struct, or its bytes; as a result a port_ptr
%% to a copy in the port process, to be freed with free/1.
-spec call(port_lib(), string() | binary(), term(), list()) ->
    {ok, term()} | {error, term()}.
call({port_lib, Pid, _} = Lib, Func, RetType, Args) ->
    NifArgs = [{cffi_type:nif_desc(T), arg_value(Lib, T, V)} || {T, V} <- check_args(Args)],
    Req = encode_request(Pid, {call, handle(Lib), to_list(Func),
                               cffi_type:nif_desc(RetType), NifArgs}),
    call_result(Pid, RetType, Req).

%% call_va/5 — variadic C function call (port safe mode).
%%
%%   NFixed: count of fixed (non-variadic) arguments.
%%   Variadic arguments get C's default promotions.
-spec call_va(port_lib(), string() | binary(), term(), pos_integer(), list()) ->
    {ok, term()} | {error, term()}.
call_va({port_lib, Pid, _} = Lib, Func, RetType, NFixed, Args)
  when is_integer(NFixed), NFixed >= 1 ->
    NifArgs = [{cffi_type:nif_desc(T), arg_value(Lib, T, V)} || {T, V} <- check_args(Args)],
    Req = encode_request(Pid, {call_va, handle(Lib), to_list(Func),
                               cffi_type:nif_desc(RetType), NFixed, NifArgs}),
    call_result(Pid, RetType, Req).

%% bind/4,5 — same as cffi:bind/4,5. The scheduler option has no meaning
%% here and is ignored; {variadic, NFixed} is honoured.
-spec bind(port_lib(), string() | binary(), term(), [term()]) ->
    {ok, port_fn()} | {error, term()}.
bind(Lib, Func, RetType, ArgTypes) ->
    bind(Lib, Func, RetType, ArgTypes, []).

-spec bind(port_lib(), string() | binary(), term(), [term()], list()) ->
    {ok, port_fn()} | {error, term()}.
bind(Lib, Func, RetType, ArgTypes, Opts) when is_list(ArgTypes), is_list(Opts) ->
    _ = [cffi_type:nif_desc(T) || T <- [RetType | ArgTypes]],   %% types exist
    NFixed = case proplists:get_value(variadic, Opts) of
        undefined -> -1;
        N when is_integer(N), N >= 1 -> N;
        Bad -> error({cffi, {bad_option, {variadic, Bad}}})
    end,
    {ok, {cffi_port_fn, Lib, to_list(Func), RetType, ArgTypes, NFixed}}.

-spec call_fn(port_fn(), list()) -> {ok, term()} | {error, term()}.
call_fn({cffi_port_fn, Lib, Func, RetType, ArgTypes, NFixed}, Args)
  when length(Args) =:= length(ArgTypes) ->
    Pairs = lists:zip(ArgTypes, Args),
    case NFixed of
        -1 -> call(Lib, Func, RetType, Pairs);
        _  -> call_va(Lib, Func, RetType, NFixed, Pairs)
    end;
call_fn({cffi_port_fn, _, _, _, ArgTypes, _}, Args) ->
    {error, {bad_arity, length(ArgTypes), length(Args)}}.

-spec alloc(port_lib(), pos_integer()) -> port_ptr().
alloc({port_lib, Pid, _}, Bytes) when is_integer(Bytes), Bytes > 0 ->
    Addr = mem_request(Pid, {alloc, Bytes}),
    {port_ptr, Pid, Addr}.

-spec alloc_type(port_lib(), term()) -> port_ptr().
alloc_type(Lib, Type) -> alloc_type(Lib, Type, 1).

-spec alloc_type(port_lib(), term(), pos_integer()) -> port_ptr().
alloc_type(Lib, Type, Count) when is_integer(Count), Count > 0 ->
    alloc(Lib, cffi_type:sizeof(Type) * Count).

-spec alloc_struct(port_lib(), atom()) -> port_ptr().
alloc_struct(Lib, StructName) ->
    alloc(Lib, cffi_type:sizeof(StructName)).

-spec free(port_ptr()) -> ok.
free({port_ptr, _, 0}) -> error({cffi, null});
free({port_ptr, Pid, Addr}) ->
    mem_request(Pid, {free, Addr}).

%% read/2, write/3: as in cffi. A struct/union reads as a pointer to it and
%% writes from a map; an array reads as a pointer to its first element and
%% writes from a list.
-spec read(port_ptr(), term()) -> term().
read({port_ptr, _, 0}, _Type) -> error({cffi, null});
read({port_ptr, Pid, Addr} = Ptr, Type) ->
    case cffi_type:resolve(Type) of
        {array, _, _} -> Ptr;
        {ptr, _}      -> read_prim(Pid, Addr, pointer);
        T ->
            case cffi_type:is_primitive(T) orelse cffi_type:lookup(T) of
                true -> read_prim(Pid, Addr, T);
                {enum, _, ToAtom} ->
                    Int = read_prim(Pid, Addr, int32),
                    maps:get(Int, ToAtom, Int);
                {struct, _, _, _} -> Ptr;
                {union,  _, _, _} -> Ptr;
                not_found -> error({cffi, {unknown_type, T}})
            end
    end;
read(Other, _Type) -> error({cffi, {bad_pointer, Other}}).

read_prim(Pid, Addr, T) ->
    ret_value(Pid, plain, mem_request(Pid, {read, Addr, type_code(T)})).

-spec write(port_ptr(), term(), term()) -> ok.
write({port_ptr, _, 0}, _Type, _Value) -> error({cffi, null});
write({port_ptr, Pid, Addr} = Ptr, Type, Value) ->
    case cffi_type:resolve(Type) of
        {array, ElemType, N} = A -> write_array(Ptr, A, ElemType, N, Value);
        {ptr, _} -> write_prim(Pid, Addr, pointer, Value);
        T ->
            case cffi_type:is_primitive(T) orelse cffi_type:lookup(T) of
                true -> write_prim(Pid, Addr, T, Value);
                {enum, _, _} ->
                    write_prim(Pid, Addr, int32, cffi_type:enum_to_int(T, Value));
                {Kind, Size, _, _} when Kind =:= struct; Kind =:= union ->
                    write_struct(Ptr, T, Size, Value);
                not_found -> error({cffi, {unknown_type, T}})
            end
    end;
write(Other, _Type, _Value) -> error({cffi, {bad_pointer, Other}}).

write_prim(Pid, Addr, T, Value) ->
    mem_request(Pid, {write, Addr, T, Value}).

write_struct(Ptr, Name, _Size, Map) when is_map(Map) ->
    map_to_struct(Ptr, Name, Map);
write_struct(Ptr, _Name, Size, Bin) when is_binary(Bin), byte_size(Bin) =:= Size ->
    write_bytes(Ptr, Bin);
write_struct(_Ptr, Name, _Size, Value) ->
    error({cffi, {bad_value, Name, Value}}).

write_array(Ptr, _A, ElemType, N, List) when is_list(List), length(List) =< N ->
    ESize = cffi_type:sizeof(ElemType),
    lists:foldl(fun(V, I) ->
        write(ptr_add(Ptr, I * ESize), ElemType, V),
        I + 1
    end, 0, List),
    ok;
write_array(Ptr, A, _ElemType, _N, Bin) when is_binary(Bin) ->
    case byte_size(Bin) =:= cffi_type:sizeof(A) of
        true  -> write_bytes(Ptr, Bin);
        false -> error({cffi, {bad_value, A, Bin}})
    end;
write_array(_Ptr, A, _ElemType, _N, Value) ->
    error({cffi, {bad_value, A, Value}}).

-spec read_bytes(port_ptr(), non_neg_integer()) -> binary().
read_bytes({port_ptr, _, 0}, _) -> error({cffi, null});
read_bytes(_Ptr, 0) -> <<>>;
read_bytes({port_ptr, Pid, Addr}, Size) ->
    mem_request(Pid, {read_bytes, Addr, Size}).

-spec write_bytes(port_ptr(), iodata()) -> ok.
write_bytes({port_ptr, _, 0}, _) -> error({cffi, null});
write_bytes({port_ptr, Pid, Addr}, Bytes) ->
    mem_request(Pid, {write_bytes, Addr, iolist_to_binary(Bytes)}).

-spec ptr_add(port_ptr(), integer()) -> port_ptr().
ptr_add({port_ptr, _, 0}, _) -> error({cffi, null});
ptr_add({port_ptr, Pid, Addr}, Offset) when is_integer(Offset) ->
    {port_ptr, Pid, Addr + Offset}.

-spec null(port_lib()) -> port_ptr().
null({port_lib, Pid, _}) -> {port_ptr, Pid, 0}.

-spec is_null(port_ptr() | null) -> boolean().
is_null(null)               -> true;
is_null({port_ptr, _, 0})   -> true;
is_null({port_ptr, _, _})   -> false.

%% -------------------------------------------------------------------------
%% Struct / union field access  (same logic as cffi.erl, uses local ops)
%% -------------------------------------------------------------------------

-spec field_ptr(port_ptr(), atom(), atom()) -> port_ptr().
field_ptr(Ptr, TypeName, FieldName) ->
    {_Type, Offset} = field(TypeName, FieldName),
    ptr_add(Ptr, Offset).

-spec struct_read(port_ptr(), atom(), atom()) -> term().
struct_read(Ptr, TypeName, FieldName) ->
    {FType, Offset} = field(TypeName, FieldName),
    read(ptr_add(Ptr, Offset), FType).

-spec struct_write(port_ptr(), atom(), atom(), term()) -> ok.
struct_write(Ptr, TypeName, FieldName, Value) ->
    {FType, Offset} = field(TypeName, FieldName),
    write(ptr_add(Ptr, Offset), FType, Value).

field(TypeName, FieldName) ->
    case cffi_type:field_info(TypeName, FieldName) of
        not_found -> error({unknown_field, TypeName, FieldName});
        Found     -> Found
    end.

%% Nested structs become maps, arrays lists (as in cffi:struct_to_map/2).
-spec struct_to_map(port_ptr(), atom()) -> map().
struct_to_map(Ptr, TypeName) ->
    maps:from_list([{FName, deep_read(ptr_add(Ptr, Off), FType)}
                    || {FName, FType, Off} <- cffi_type:fields(TypeName)]).

deep_read(Ptr, Type) ->
    case cffi_type:resolve(Type) of
        {array, ElemType, N} ->
            ESize = cffi_type:sizeof(ElemType),
            [deep_read(ptr_add(Ptr, I * ESize), ElemType) || I <- lists:seq(0, N - 1)];
        T when is_atom(T) ->
            case cffi_type:is_primitive(T) orelse cffi_type:lookup(T) of
                {Kind, _, _, _} when Kind =:= struct; Kind =:= union ->
                    struct_to_map(Ptr, T);
                _ -> read(Ptr, T)
            end;
        T -> read(Ptr, T)
    end.

-spec map_to_struct(port_ptr(), atom(), map()) -> ok.
map_to_struct(Ptr, TypeName, Map) when is_map(Map) ->
    Fields = cffi_type:fields(TypeName),
    case maps:keys(Map) -- [F || {F, _, _} <- Fields] of
        []      -> ok;
        Unknown -> error({cffi, {unknown_fields, TypeName, Unknown}})
    end,
    lists:foreach(fun({FName, FType, Off}) ->
        case maps:find(FName, Map) of
            {ok, V} -> write(ptr_add(Ptr, Off), FType, V);
            error   -> ok
        end
    end, Fields).

%% -------------------------------------------------------------------------
%% Array access
%% -------------------------------------------------------------------------

-spec array_ptr(port_ptr(), term(), non_neg_integer()) -> port_ptr().
array_ptr(Ptr, ElemType, Index) when is_integer(Index), Index >= 0 ->
    ptr_add(Ptr, cffi_type:sizeof(ElemType) * Index).

-spec array_read(port_ptr(), term(), non_neg_integer()) -> term().
array_read(Ptr, ElemType, Index) ->
    read(array_ptr(Ptr, ElemType, Index), ElemType).

-spec array_write(port_ptr(), term(), non_neg_integer(), term()) -> ok.
array_write(Ptr, ElemType, Index, Value) ->
    write(array_ptr(Ptr, ElemType, Index), ElemType, Value).

%% -------------------------------------------------------------------------
%% Scoped allocation
%% -------------------------------------------------------------------------

-spec with_alloc(port_lib(), pos_integer(), fun((port_ptr()) -> R)) -> R.
with_alloc(Lib, Bytes, Fun) ->
    Ptr = alloc(Lib, Bytes),
    try Fun(Ptr)
    after free(Ptr)
    end.

-spec with_alloc(port_lib(), term(), pos_integer(), fun((port_ptr()) -> R)) -> R.
with_alloc(Lib, Type, Count, Fun) ->
    with_alloc(Lib, cffi_type:sizeof(Type) * Count, Fun).

%% -------------------------------------------------------------------------
%% Requests
%% -------------------------------------------------------------------------

%% Send an encoded request to the library's server and wait for the reply.
%% Encoding happens in the caller, so a bad argument raises here and
%% leaves the server and its port alone.
request(Pid, {Body, Kind}, Timeout) ->
    gen_server:call(Pid, {request, Body, Kind}, Timeout).

call_result(Pid, RetType, Req) ->
    try request(Pid, Req, 30000) of
        {ok, Val} -> {ok, ret_value(Pid, ret_kind(RetType), Val)};
        Err       -> Err
    catch
        exit:{Reason, {gen_server, call, _}} when Reason =/= timeout ->
            {error, port_crashed}
    end.

%% A memory request: the result, or {cffi, Reason} raised.
mem_request(Pid, Req) ->
    try request(Pid, encode_request(Pid, Req), 10000) of
        ok              -> ok;
        {ok, Val}       -> Val;
        {error, Reason} -> error({cffi, Reason})
    catch
        exit:{Reason, {gen_server, call, _}} when Reason =/= timeout ->
            error({cffi, port_crashed})
    end.

handle({port_lib, _, Handle}) -> Handle.

check_args(Args) ->
    [case A of
         {_, _} -> A;
         _      -> error({cffi, {bad_arg, A}})
     end || A <- Args].

%% Argument value for the wire: enum atoms become integers, a struct by
%% value becomes its bytes.
arg_value(Lib, Type, Value) ->
    case cffi_type:resolve(Type) of
        T when is_atom(T) ->
            case cffi_type:is_primitive(T) orelse cffi_type:lookup(T) of
                {enum, _, _} -> cffi_type:enum_to_int(T, Value);
                {struct, Size, _, _} -> struct_bytes(Lib, T, Size, Value);
                _ -> Value
            end;
        _ -> Value
    end.

struct_bytes(_Lib, _Name, Size, Bin) when is_binary(Bin), byte_size(Bin) =:= Size -> Bin;
struct_bytes(Lib, Name, Size, Map) when is_map(Map) ->
    with_alloc(Lib, Size, fun(P) ->
        map_to_struct(P, Name, Map),
        read_bytes(P, Size)
    end);
struct_bytes(_Lib, _Name, Size, {port_ptr, _, _} = P) -> read_bytes(P, Size);
struct_bytes(_Lib, Name, _Size, V) -> error({cffi, {bad_value, Name, V}}).

ret_kind(Type) ->
    case cffi_type:resolve(Type) of
        T when is_atom(T) ->
            case cffi_type:is_primitive(T) orelse cffi_type:lookup(T) of
                {enum, _, ToAtom} -> {enum, ToAtom};
                _ -> plain
            end;
        _ -> plain
    end.

%% Wrap raw addresses from the port as port_ptr; map enum results to atoms.
ret_value(Pid, _Kind, {raw_ptr, Addr})                -> {port_ptr, Pid, Addr};
ret_value(_Pid, {enum, ToAtom}, V) when is_integer(V) -> maps:get(V, ToAtom, V);
ret_value(_Pid, _Kind, V)                             -> V.

%% -------------------------------------------------------------------------
%% gen_server callbacks
%% -------------------------------------------------------------------------

init([Owner]) ->
    %% Stop with the process that loaded the library: nothing else can
    %% reach this server's pointers.
    erlang:monitor(process, Owner),
    PrivDir = code:priv_dir(cffi),
    Exe = filename:join(PrivDir, "cffi_port"),
    Port = open_port({spawn_executable, Exe},
                     [{packet, 4}, binary, exit_status, use_stdio]),
    {ok, #state{port = Port, seq = 0, waiting = undefined, queue = queue:new()}}.

handle_call(get_port, _From, S) ->
    {reply, S#state.port, S};

handle_call({request, Body, Kind}, From, #state{waiting = undefined} = S) ->
    {noreply, send_request(From, Body, Kind, S)};

handle_call({request, Body, Kind}, From, #state{queue = Q} = S) ->
    %% The port handles one request at a time; later ones wait their turn.
    {noreply, S#state{queue = queue:in({From, Body, Kind}, Q)}}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({Port, {data, Data}},
            #state{port = Port, waiting = {From, Kind}} = S) ->
    gen_server:reply(From, decode_response(Kind, Data)),
    {noreply, next_request(S#state{waiting = undefined})};

handle_info({Port, {exit_status, Status}}, #state{port = Port} = S) ->
    fail_all({error, {port_crashed, Status}}, S),
    {stop, {port_crashed, Status}, S#state{waiting = undefined, queue = queue:new()}};

handle_info({'EXIT', Port, Reason}, #state{port = Port} = S) ->
    fail_all({error, {port_exited, Reason}}, S),
    {stop, {port_exited, Reason}, S#state{waiting = undefined, queue = queue:new()}};

handle_info({'DOWN', _Ref, process, _Owner, _Reason}, S) ->
    {stop, normal, S};

handle_info(_Info, S) -> {noreply, S}.

terminate(_Reason, #state{port = Port}) ->
    try port_close(Port) catch error:_ -> ok end,
    ok.

code_change(_OldVsn, S, _Extra) -> {ok, S}.

send_request(From, Body, Kind, #state{port = Port, seq = Seq} = S) ->
    port_command(Port, [<<Seq:32>>, Body]),
    S#state{seq = (Seq + 1) band 16#FFFFFFFF, waiting = {From, Kind}}.

next_request(#state{queue = Q} = S) ->
    case queue:out(Q) of
        {{value, {From, Body, Kind}}, Q1} ->
            send_request(From, Body, Kind, S#state{queue = Q1});
        {empty, _} ->
            S
    end.

fail_all(Reply, #state{waiting = W, queue = Q}) ->
    [gen_server:reply(From, Reply) || {From, _} <- [W || W =/= undefined]],
    [gen_server:reply(From, Reply) || {From, _, _} <- queue:to_list(Q)],
    ok.

%% -------------------------------------------------------------------------
%% Request encoding
%% -------------------------------------------------------------------------

%% encode_request(Pid, Req) -> {Body, RespKind}. The server adds the
%% sequence number in front of Body. Pid is the library's server: a
%% pointer of another library can't be used with it.
encode_request(_Pid, {load_lib, Path}) ->
    PBin = unicode:characters_to_binary(Path),
    {<<?OP_LOAD_LIB:8, (byte_size(PBin)):16, PBin/binary>>, handle};

encode_request(Pid, {call, Handle, FuncName, RetDesc, Args}) ->
    FBin    = list_to_binary(FuncName),
    ArgsBin = iolist_to_binary([[encode_type(D), encode_value(Pid, D, V)] || {D, V} <- Args]),
    {<<?OP_CALL:8, Handle:64, (byte_size(FBin)):16, FBin/binary,
       (encode_type(RetDesc))/binary, (length(Args)):16, ArgsBin/binary>>, typed};

encode_request(Pid, {call_va, Handle, FuncName, RetDesc, NFixed, Args}) ->
    FBin    = list_to_binary(FuncName),
    ArgsBin = iolist_to_binary([[encode_type(D), encode_value(Pid, D, V)] || {D, V} <- Args]),
    {<<?OP_CALL_VA:8, Handle:64, (byte_size(FBin)):16, FBin/binary,
       (encode_type(RetDesc))/binary, NFixed:16, (length(Args)):16, ArgsBin/binary>>,
     typed};

encode_request(_Pid, {alloc, Bytes}) ->
    {<<?OP_ALLOC:8, Bytes:64>>, handle};

encode_request(_Pid, {free, Addr}) ->
    {<<?OP_FREE:8, Addr:64>>, empty};

encode_request(_Pid, {read, Addr, TypeCode}) ->
    {<<?OP_READ:8, Addr:64, TypeCode:8>>, typed};

encode_request(Pid, {write, Addr, Type, Value}) ->
    Code = type_code(Type),
    {<<?OP_WRITE:8, Addr:64, Code:8, (encode_value(Pid, Type, Value))/binary>>,
     empty};

encode_request(_Pid, {read_bytes, Addr, Size}) ->
    {<<?OP_READ_BYTES:8, Addr:64, Size:32>>, raw_bytes};

encode_request(_Pid, {write_bytes, Addr, Bytes}) ->
    {<<?OP_WRITE_BYTES:8, Addr:64, (byte_size(Bytes)):32, Bytes/binary>>, empty}.

%% A NIF type descriptor on the wire.
encode_type({struct, Elems}) ->
    iolist_to_binary([<<?PT_STRUCT:8, (length(Elems)):16>> | [encode_type(E) || E <- Elems]]);
encode_type(T) ->
    <<(type_code(T)):8>>.

encode_value(_Pid, {struct, _}, Bytes) when is_binary(Bytes) ->
    <<(byte_size(Bytes)):32, Bytes/binary>>;
encode_value(_Pid, void,   _)     -> <<>>;
encode_value(_Pid, bool,   true)  -> <<1:8>>;
encode_value(_Pid, bool,   false) -> <<0:8>>;
encode_value(_Pid, bool,   N) when is_integer(N) -> <<(case N of 0 -> 0; _ -> 1 end):8>>;
encode_value(_Pid, int8,   V) when is_integer(V) -> <<V:8/signed>>;
encode_value(_Pid, uint8,  V) when is_integer(V) -> <<V:8/unsigned>>;
encode_value(_Pid, int16,  V) when is_integer(V) -> <<V:16/signed-big>>;
encode_value(_Pid, uint16, V) when is_integer(V) -> <<V:16/unsigned-big>>;
encode_value(_Pid, int32,  V) when is_integer(V) -> <<V:32/signed-big>>;
encode_value(_Pid, uint32, V) when is_integer(V) -> <<V:32/unsigned-big>>;
encode_value(_Pid, int64,  V) when is_integer(V) -> <<V:64/signed-big>>;
encode_value(_Pid, uint64, V) when is_integer(V) -> <<V:64/unsigned-big>>;
encode_value(_Pid, float,  V) when is_number(V)  -> <<V:32/float-big>>;
encode_value(_Pid, double, V) when is_number(V)  -> <<V:64/float-big>>;
encode_value(_Pid, pointer, null) -> <<0:64>>;
encode_value(Pid, pointer, {port_ptr, Pid, Addr}) -> <<Addr:64>>;
encode_value(_Pid, pointer, {port_ptr, _, _} = P) -> error({cffi, {foreign_pointer, P}});
encode_value(_Pid, string, null)  -> <<16#FFFFFFFF:32>>;
encode_value(_Pid, string, S) when is_binary(S); is_list(S) ->
    B = iolist_to_binary(S),
    case binary:match(B, <<0>>) of
        nomatch -> <<(byte_size(B)):32, B/binary>>;
        _       -> error({cffi, {bad_value, string, S}})   %% would truncate
    end;
encode_value(_Pid, Type, V) -> error({cffi, {bad_value, Type, V}}).

%% -------------------------------------------------------------------------
%% Response decoding
%% -------------------------------------------------------------------------

decode_response(_Kind, <<_Seq:32, ?STATUS_ERR:8, Msg/binary>>) ->
    {error, Msg};
decode_response(empty, <<_Seq:32, ?STATUS_OK:8>>) ->
    ok;
decode_response(handle, <<_Seq:32, ?STATUS_OK:8, Handle:64>>) ->
    {ok, Handle};
decode_response(typed, <<_Seq:32, ?STATUS_OK:8, TypeCode:8, Rest/binary>>) ->
    {ok, decode_typed(TypeCode, Rest)};
decode_response(raw_bytes, <<_Seq:32, ?STATUS_OK:8, Data/binary>>) ->
    {ok, Data};
decode_response(Kind, Data) ->
    {error, {bad_response, Kind, Data}}.

decode_typed(?PT_VOID,    _)                                        -> ok;
decode_typed(?PT_BOOL,    <<V:8, _/binary>>)                        -> V =/= 0;
decode_typed(?PT_INT8,    <<V:8/signed, _/binary>>)                 -> V;
decode_typed(?PT_UINT8,   <<V:8/unsigned, _/binary>>)               -> V;
decode_typed(?PT_INT16,   <<V:16/signed-big, _/binary>>)            -> V;
decode_typed(?PT_UINT16,  <<V:16/unsigned-big, _/binary>>)          -> V;
decode_typed(?PT_INT32,   <<V:32/signed-big, _/binary>>)            -> V;
decode_typed(?PT_UINT32,  <<V:32/unsigned-big, _/binary>>)          -> V;
decode_typed(?PT_INT64,   <<V:64/signed-big, _/binary>>)            -> V;
decode_typed(?PT_UINT64,  <<V:64/unsigned-big, _/binary>>)          -> V;
decode_typed(?PT_FLOAT,   <<V:32/float-big, _/binary>>)             -> V;
decode_typed(?PT_DOUBLE,  <<V:64/float-big, _/binary>>)             -> V;
decode_typed(?PT_POINTER, <<0:64, _/binary>>)                       -> null;
decode_typed(?PT_POINTER, <<Addr:64/unsigned-big, _/binary>>)       -> {raw_ptr, Addr};
decode_typed(?PT_STRUCT,  <<0:64, _/binary>>)                       -> null;
decode_typed(?PT_STRUCT,  <<Addr:64/unsigned-big, _/binary>>)       -> {raw_ptr, Addr};
decode_typed(?PT_STRING,  <<16#FFFFFFFF:32/unsigned-big, _/binary>>) -> null;
decode_typed(?PT_STRING,  <<Len:32/unsigned-big, Data:Len/bytes, _/binary>>) -> Data;
decode_typed(_, _)                                                  -> undefined.

%% -------------------------------------------------------------------------
%% Type helpers
%% -------------------------------------------------------------------------

type_code(void)    -> ?PT_VOID;
type_code(bool)    -> ?PT_BOOL;
type_code(int8)    -> ?PT_INT8;
type_code(uint8)   -> ?PT_UINT8;
type_code(int16)   -> ?PT_INT16;
type_code(uint16)  -> ?PT_UINT16;
type_code(int32)   -> ?PT_INT32;
type_code(uint32)  -> ?PT_UINT32;
type_code(int64)   -> ?PT_INT64;
type_code(uint64)  -> ?PT_UINT64;
type_code(float)   -> ?PT_FLOAT;
type_code(double)  -> ?PT_DOUBLE;
type_code(pointer) -> ?PT_POINTER;
type_code(string)  -> ?PT_STRING;
type_code(T)       -> error({cffi, {bad_type, T}}).

to_list(S) when is_list(S)   -> S;
to_list(B) when is_binary(B) -> binary_to_list(B).
