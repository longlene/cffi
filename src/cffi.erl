%% cffi.erl — Erlang CFFI public API
%%
%% Quick start:
%%
%%   %% Primitive call
%%   {ok, Lib} = cffi:load("libm.so.6"),
%%   {ok, 2.0} = cffi:call(Lib, "sqrt", double, [{double, 4.0}]),
%%
%%   %% Bind once, call many times (symbol and signature are prepared once)
%%   {ok, Sqrt} = cffi:bind(Lib, "sqrt", double, [double]),
%%   {ok, 3.0}  = cffi:call_fn(Sqrt, [9.0]),
%%
%%   %% Define a struct, allocate, read/write fields
%%   cffi:defcstruct(point, [{x, double}, {y, double}]),
%%   Ptr = cffi:alloc_struct(point),
%%   cffi:struct_write(Ptr, point, x, 1.5),
%%   cffi:struct_write(Ptr, point, y, 2.5),
%%   #{x := 1.5, y := 2.5} = cffi:struct_to_map(Ptr, point),
%%   cffi:free(Ptr).
%%
%% Type specs:
%%   Primitive : void | bool | int8 | uint8 | int16 | uint16
%%             | int32 | uint32 | int64 | uint64 | float | double
%%             | pointer | string
%%   C names   : char | short | int | long | size_t | ... (see cffi_type)
%%   Composite : {array, ElemType, N} | {ptr, PointeeType}
%%             | RegisteredName
%%
%% Errors:
%%   call/3,4, call_va/5, bind/4,5 and call_fn/2 return {error, Reason}
%%   when the C side can't be reached (missing symbol, bad argument value).
%%   Everything else raises: memory errors raise {cffi, Reason}
%%   (out_of_bounds, freed, null, not_owner, alloc_failed, ...).

-module(cffi).

-export([
    %% Library
    load/1,

    %% Type definitions (delegated to cffi_type)
    defcstruct/2,
    defcunion/2,
    defcenum/2,
    defctype/2,

    %% Calling C functions
    call/3,     %% call(Lib, Func, RetType)
    call/4,     %% call(Lib, Func, RetType, [{ArgType, ArgVal}])
    call_va/5,  %% call_va(Lib, Func, RetType, NFixed, [{ArgType, ArgVal}])
    bind/4,     %% bind(Lib, Func, RetType, [ArgType]) -> {ok, Fn}
    bind/5,     %% bind(Lib, Func, RetType, [ArgType], Opts)
    call_fn/2,  %% call_fn(Fn, [ArgVal])

    %% Memory allocation
    alloc/1,        %% alloc(Bytes)
    alloc_type/1,   %% alloc_type(TypeAtom)   → sizeof(Type) bytes
    alloc_type/2,   %% alloc_type(TypeAtom, N) → N×sizeof(Type) bytes
    alloc_struct/1, %% alloc_struct(StructName)
    free/1,

    %% Raw memory read / write
    read/2,         %% read(Ptr, TypeSpec)
    write/3,        %% write(Ptr, TypeSpec, Value)
    read_bytes/2,
    write_bytes/2,

    %% Struct / union field access
    field_ptr/3,        %% field_ptr(Ptr, StructName, FieldName) -> Ptr
    struct_read/3,      %% struct_read(Ptr, StructName, FieldName) -> Value
    struct_write/4,     %% struct_write(Ptr, StructName, FieldName, Value) -> ok
    struct_to_map/2,    %% struct_to_map(Ptr, StructName) -> map()
    map_to_struct/3,    %% map_to_struct(Ptr, StructName, map()) -> ok

    %% Array element access
    array_ptr/3,    %% array_ptr(Ptr, ElemType, Index) -> Ptr
    array_read/3,   %% array_read(Ptr, ElemType, Index) -> Value
    array_write/4,  %% array_write(Ptr, ElemType, Index, Value) -> ok

    %% Pointer utilities
    ptr_add/2,
    null/0,
    is_null/1,
    type_size/1,
    align_of/1,

    %% Scoped allocation
    with_alloc/2,   %% with_alloc(Bytes, fun(Ptr) -> R) -> R
    with_alloc/3    %% with_alloc(Type, Count, fun(Ptr) -> R) -> R
]).

-export_type([fn/0]).

-opaque fn() :: {cffi_fn, reference(), RetKind :: term(), [ArgKind :: term()],
                 Sched :: dirty_cpu | dirty_io | normal}.

-define(IS_PRIM(T), (T =:= int32 orelse T =:= double orelse T =:= pointer orelse
                     T =:= int64 orelse T =:= uint8 orelse T =:= int8 orelse
                     T =:= uint32 orelse T =:= uint64 orelse T =:= float orelse
                     T =:= int16 orelse T =:= uint16 orelse T =:= bool orelse
                     T =:= string)).

%% -------------------------------------------------------------------------
%% Type definitions
%% -------------------------------------------------------------------------

-spec defcstruct(atom(), [{atom(), term()}]) -> ok.
defcstruct(Name, Fields) -> cffi_type:defcstruct(Name, Fields).

-spec defcunion(atom(), [{atom(), term()}]) -> ok.
defcunion(Name, Fields) -> cffi_type:defcunion(Name, Fields).

-spec defcenum(atom(), list()) -> ok.
defcenum(Name, Values) -> cffi_type:defcenum(Name, Values).

-spec defctype(atom(), term()) -> ok.
defctype(Name, TypeSpec) -> cffi_type:defctype(Name, TypeSpec).

%% -------------------------------------------------------------------------
%% Library loading
%% -------------------------------------------------------------------------

-spec load(string() | binary()) -> {ok, reference()} | {error, term()}.
load(Path) ->
    cffi_nif:lib_open(to_list(Path)).

%% -------------------------------------------------------------------------
%% Calling C functions
%%
%% A struct type passes and returns the struct by value. As an argument it
%% takes a map of fields, a pointer to the struct, or its bytes; as a
%% result it comes back as a pointer to a fresh copy (GC frees it).
%% -------------------------------------------------------------------------

-spec call(reference(), string() | binary(), term()) ->
    {ok, term()} | {error, term()}.
call(Lib, Func, RetType) ->
    call(Lib, Func, RetType, []).

-spec call(reference(), string() | binary(), term(), list()) ->
    {ok, term()} | {error, term()}.
call(Lib, Func, RetType, Args) ->
    NifArgs = [nif_arg(A) || A <- Args],
    ret(ret_kind(RetType),
        cffi_nif:call(Lib, to_list(Func), cffi_type:nif_desc(RetType), NifArgs)).

%% call_va/5 — variadic C function call.
%%
%%   NFixed: count of fixed (non-variadic) arguments.
%%           Must satisfy 1 =< NFixed =< length(Args).
%%   Variadic arguments get C's default promotions (float to double,
%%   small integers to int).
%%
%%   Example:
%%     {ok, N} = cffi:call_va(Lib, "snprintf", int32, 3,
%%                 [{pointer, Buf}, {uint64, BufSize},
%%                  {string, "x=%d y=%.2f"},
%%                  {int32, 42}, {double, 3.14}])
-spec call_va(reference(), string() | binary(), term(), pos_integer(), list()) ->
    {ok, term()} | {error, term()}.
call_va(Lib, Func, RetType, NFixed, Args) ->
    NifArgs = [nif_arg(A) || A <- Args],
    ret(ret_kind(RetType),
        cffi_nif:call_va(Lib, to_list(Func), cffi_type:nif_desc(RetType),
                         NFixed, NifArgs)).

%% bind(Lib, Func, RetType, ArgTypes[, Opts]) -> {ok, Fn} | {error, Reason}
%%
%% Looks the symbol up and prepares the call once; call_fn/2 then only
%% converts the arguments. Opts:
%%   {scheduler, dirty_cpu | dirty_io | normal}
%%       dirty_cpu (default) for ordinary work, dirty_io for calls that
%%       block (I/O, sleeping, waiting on locks), normal for calls that
%%       return within a few microseconds; a long call on a normal
%%       scheduler stalls the VM.
%%   {variadic, NFixed}
%%       a variadic function called with exactly these argument types.
%% The bound function keeps its library loaded.
-spec bind(reference(), string() | binary(), term(), [term()]) ->
    {ok, fn()} | {error, term()}.
bind(Lib, Func, RetType, ArgTypes) ->
    bind(Lib, Func, RetType, ArgTypes, []).

-spec bind(reference(), string() | binary(), term(), [term()], list()) ->
    {ok, fn()} | {error, term()}.
bind(Lib, Func, RetType, ArgTypes, Opts) when is_list(ArgTypes), is_list(Opts) ->
    Sched = proplists:get_value(scheduler, Opts, dirty_cpu),
    lists:member(Sched, [dirty_cpu, dirty_io, normal])
        orelse error({cffi, {bad_option, {scheduler, Sched}}}),
    NFixed = case proplists:get_value(variadic, Opts) of
        undefined -> -1;
        N when is_integer(N), N >= 1 -> N;
        Bad -> error({cffi, {bad_option, {variadic, Bad}}})
    end,
    Descs = [cffi_type:nif_desc(T) || T <- ArgTypes],
    case cffi_nif:fn_bind(Lib, to_list(Func), cffi_type:nif_desc(RetType),
                          Descs, NFixed) of
        {ok, Res} ->
            {ok, {cffi_fn, Res, ret_kind(RetType),
                  [arg_kind(T) || T <- ArgTypes], Sched}};
        Err ->
            Err
    end.

%% call_fn(Fn, ArgValues) -> {ok, Result} | {error, Reason}
-spec call_fn(fn(), list()) -> {ok, term()} | {error, term()}.
call_fn({cffi_fn, Res, RetKind, ArgKinds, Sched}, Args)
  when length(Args) =:= length(ArgKinds) ->
    Vals = lists:zipwith(fun arg_value/2, ArgKinds, Args),
    ret(RetKind, case Sched of
        dirty_cpu -> cffi_nif:fn_call(Res, Vals);
        dirty_io  -> cffi_nif:fn_call_io(Res, Vals);
        normal    -> cffi_nif:fn_call_normal(Res, Vals)
    end);
call_fn({cffi_fn, _, _, ArgKinds, _}, Args) ->
    {error, {bad_arity, length(ArgKinds), length(Args)}}.

%% -------------------------------------------------------------------------
%% Memory allocation
%% -------------------------------------------------------------------------

-spec alloc(pos_integer()) -> reference().
alloc(Bytes) when is_integer(Bytes), Bytes > 0 ->
    cffi_nif:mem_alloc(Bytes).

-spec alloc_type(term()) -> reference().
alloc_type(Type) -> alloc_type(Type, 1).

-spec alloc_type(term(), pos_integer()) -> reference().
alloc_type(Type, Count) when is_integer(Count), Count > 0 ->
    alloc(cffi_type:sizeof(Type) * Count).

-spec alloc_struct(atom()) -> reference().
alloc_struct(StructName) ->
    alloc(cffi_type:sizeof(StructName)).

-spec free(reference()) -> ok.
free(null) -> error({cffi, null});
free(Ptr) ->
    cffi_nif:mem_free(Ptr).

%% -------------------------------------------------------------------------
%% Raw memory read / write
%%
%% read/2:
%%   enum         → integer read, then mapped to atom
%%   typedef      → resolved to underlying type
%%   struct/union → a pointer to the sub-object (use struct_to_map/2 for
%%                  its fields)
%%   array        → a pointer to its first element
%%   primitive    → the value
%%
%% write/3 also takes a map for a struct/union, a list for an array, and
%% the raw bytes for either.
%% -------------------------------------------------------------------------

-spec read(reference(), term()) -> term().
read(null, _Type) -> error({cffi, null});
read(Ptr, Type) when ?IS_PRIM(Type) ->
    cffi_nif:mem_read(Ptr, Type);
read(Ptr, Type) ->
    case cffi_type:resolve(Type) of
        {array, _, _}  -> cffi_nif:ptr_add(Ptr, 0);
        {ptr, _}       -> cffi_nif:mem_read(Ptr, pointer);
        T ->
            case cffi_type:is_primitive(T) of
                true -> cffi_nif:mem_read(Ptr, T);
                false ->
                    case cffi_type:lookup(T) of
                        {enum, _, ToAtom} ->
                            Int = cffi_nif:mem_read(Ptr, int32),
                            maps:get(Int, ToAtom, Int);
                        {struct, _, _, _} -> cffi_nif:ptr_add(Ptr, 0);
                        {union,  _, _, _} -> cffi_nif:ptr_add(Ptr, 0);
                        not_found -> error({cffi, {unknown_type, T}})
                    end
            end
    end.

-spec write(reference(), term(), term()) -> ok.
write(null, _Type, _Value) -> error({cffi, null});
write(Ptr, Type, Value) when ?IS_PRIM(Type) ->
    cffi_nif:mem_write(Ptr, Type, Value);
write(Ptr, Type, Value) ->
    case cffi_type:resolve(Type) of
        {array, ElemType, N} = A ->
            write_array(Ptr, A, ElemType, N, Value);
        {ptr, _} ->
            cffi_nif:mem_write(Ptr, pointer, Value);
        T ->
            case cffi_type:is_primitive(T) of
                true -> cffi_nif:mem_write(Ptr, T, Value);
                false ->
                    case cffi_type:lookup(T) of
                        {enum, _, _} ->
                            cffi_nif:mem_write(Ptr, int32, cffi_type:enum_to_int(T, Value));
                        {Kind, Size, _, _} when Kind =:= struct; Kind =:= union ->
                            write_struct(Ptr, T, Size, Value);
                        not_found ->
                            error({cffi, {unknown_type, T}})
                    end
            end
    end.

write_struct(Ptr, Name, _Size, Map) when is_map(Map) ->
    map_to_struct(Ptr, Name, Map);
write_struct(Ptr, _Name, Size, Bin) when is_binary(Bin), byte_size(Bin) =:= Size ->
    write_bytes(Ptr, Bin);
write_struct(_Ptr, Name, _Size, Value) ->
    error({cffi, {bad_value, Name, Value}}).

write_array(Ptr, _A, ElemType, N, List) when is_list(List), length(List) =< N ->
    ESize = cffi_type:sizeof(ElemType),
    lists:foldl(fun(V, I) ->
        write(cffi_nif:ptr_add(Ptr, I * ESize), ElemType, V),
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

-spec read_bytes(reference(), non_neg_integer()) -> binary().
read_bytes(null, _) -> error({cffi, null});
read_bytes(Ptr, Size) -> cffi_nif:mem_read_bytes(Ptr, Size).

-spec write_bytes(reference(), iodata()) -> ok.
write_bytes(null, _) -> error({cffi, null});
write_bytes(Ptr, Bytes) -> cffi_nif:mem_write_bytes(Ptr, Bytes).

%% -------------------------------------------------------------------------
%% Struct / union field access
%% -------------------------------------------------------------------------

%% Return a pointer to a named field within a struct/union.
-spec field_ptr(reference(), atom(), atom()) -> reference().
field_ptr(Ptr, TypeName, FieldName) ->
    {_Type, Offset} = field(TypeName, FieldName),
    ptr_add(Ptr, Offset).

-spec struct_read(reference(), atom(), atom()) -> term().
struct_read(Ptr, TypeName, FieldName) ->
    {FType, Offset} = field(TypeName, FieldName),
    read(ptr_add(Ptr, Offset), FType).

-spec struct_write(reference(), atom(), atom(), term()) -> ok.
struct_write(Ptr, TypeName, FieldName, Value) ->
    {FType, Offset} = field(TypeName, FieldName),
    write(ptr_add(Ptr, Offset), FType, Value).

field(TypeName, FieldName) ->
    case cffi_type:field_info(TypeName, FieldName) of
        not_found -> error({unknown_field, TypeName, FieldName});
        Found     -> Found
    end.

%% Read all fields of a struct into a map #{field_name => value}. Nested
%% structs and unions become maps, arrays become lists, so the result can
%% go back through map_to_struct/3.
-spec struct_to_map(reference(), atom()) -> map().
struct_to_map(Ptr, TypeName) ->
    maps:from_list([{FName, deep_read(ptr_add(Ptr, Offset), FType)}
                    || {FName, FType, Offset} <- cffi_type:fields(TypeName)]).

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

%% Write map values into struct fields (unmentioned fields are unchanged).
%% A nested struct takes a map, an array a list.
-spec map_to_struct(reference(), atom(), map()) -> ok.
map_to_struct(Ptr, TypeName, Map) when is_map(Map) ->
    Fields = cffi_type:fields(TypeName),
    Known = [F || {F, _, _} <- Fields],
    case maps:keys(Map) -- Known of
        []      -> ok;
        Unknown -> error({cffi, {unknown_fields, TypeName, Unknown}})
    end,
    lists:foreach(fun({FName, FType, Offset}) ->
        case maps:find(FName, Map) of
            {ok, Val} -> write(ptr_add(Ptr, Offset), FType, Val);
            error     -> ok
        end
    end, Fields).

%% -------------------------------------------------------------------------
%% Array element access
%% -------------------------------------------------------------------------

-spec array_ptr(reference(), term(), non_neg_integer()) -> reference().
array_ptr(Ptr, ElemType, Index) when is_integer(Index), Index >= 0 ->
    ptr_add(Ptr, cffi_type:sizeof(ElemType) * Index).

-spec array_read(reference(), term(), non_neg_integer()) -> term().
array_read(Ptr, ElemType, Index) ->
    read(array_ptr(Ptr, ElemType, Index), ElemType).

-spec array_write(reference(), term(), non_neg_integer(), term()) -> ok.
array_write(Ptr, ElemType, Index, Value) ->
    write(array_ptr(Ptr, ElemType, Index), ElemType, Value).

%% -------------------------------------------------------------------------
%% Pointer utilities
%% -------------------------------------------------------------------------

-spec ptr_add(reference(), integer()) -> reference().
ptr_add(null, _) -> error({cffi, null});
ptr_add(Ptr, Offset) -> cffi_nif:ptr_add(Ptr, Offset).

%% A null pointer. Functions returning NULL give the atom null, which
%% works anywhere a pointer does too.
-spec null() -> reference().
null() -> cffi_nif:ptr_null().

-spec is_null(reference() | null) -> boolean().
is_null(Ptr) -> cffi_nif:ptr_is_null(Ptr).

-spec type_size(term()) -> non_neg_integer().
type_size(Type) -> cffi_type:sizeof(Type).

-spec align_of(term()) -> pos_integer().
align_of(Type) -> cffi_type:alignof(Type).

%% -------------------------------------------------------------------------
%% Scoped allocation
%% -------------------------------------------------------------------------

-spec with_alloc(pos_integer(), fun((reference()) -> R)) -> R.
with_alloc(Bytes, Fun) ->
    Ptr = alloc(Bytes),
    try Fun(Ptr)
    after cffi_nif:mem_free(Ptr)
    end.

-spec with_alloc(term(), pos_integer(), fun((reference()) -> R)) -> R.
with_alloc(Type, Count, Fun) ->
    with_alloc(cffi_type:sizeof(Type) * Count, Fun).

%% -------------------------------------------------------------------------
%% Internal: argument and result conversion
%% -------------------------------------------------------------------------

%% How a value of a type crosses into C, worked out once per type.
arg_kind(Type) ->
    case cffi_type:resolve(Type) of
        T when is_atom(T) ->
            case cffi_type:is_primitive(T) orelse cffi_type:lookup(T) of
                true                      -> plain;
                {enum, ToInt, _}          -> {enum, T, ToInt};
                {struct, Size, _, _}      -> {struct, T, Size};
                _                         -> plain
            end;
        _ -> plain
    end.

ret_kind(Type) ->
    case cffi_type:resolve(Type) of
        T when is_atom(T) ->
            case cffi_type:is_primitive(T) orelse cffi_type:lookup(T) of
                {enum, _, ToAtom} -> {enum, ToAtom};
                _                 -> plain
            end;
        _ -> plain
    end.

arg_value(plain, V) -> V;
arg_value({enum, _, ToInt}, A) when is_atom(A) ->
    case maps:find(A, ToInt) of
        {ok, V} -> V;
        error   -> A    %% the NIF rejects it as a bad argument
    end;
arg_value({enum, _, _}, V) -> V;
arg_value({struct, Name, Size}, V) -> struct_bytes(Name, Size, V).

%% A struct passed by value travels as its bytes.
struct_bytes(_Name, Size, Bin) when is_binary(Bin), byte_size(Bin) =:= Size -> Bin;
struct_bytes(Name, Size, Map) when is_map(Map) ->
    with_alloc(Size, fun(P) ->
        map_to_struct(P, Name, Map),
        cffi_nif:mem_read_bytes(P, Size)
    end);
struct_bytes(_Name, Size, Ptr) when is_reference(Ptr) ->
    cffi_nif:mem_read_bytes(Ptr, Size);
struct_bytes(Name, _Size, V) ->
    error({cffi, {bad_value, Name, V}}).

%% For call/4: map user-facing {Type, Value} to the NIF's {Desc, Value}.
nif_arg({Type, Value}) ->
    Kind = arg_kind(Type),
    case {Kind, Value} of
        {{enum, _, ToInt}, A} when is_atom(A) ->
            case maps:find(A, ToInt) of
                {ok, _} -> ok;
                error   -> error({bad_enum_value, Type, A})
            end;
        _ -> ok
    end,
    {cffi_type:nif_desc(Type), arg_value(Kind, Value)};
nif_arg(Bad) ->
    error({cffi, {bad_arg, Bad}}).

ret(Kind, {ok, Val}) -> {ok, ret_value(Kind, Val)};
ret(_Kind, Err)      -> Err.

ret_value({enum, ToAtom}, Val) when is_integer(Val) -> maps:get(Val, ToAtom, Val);
ret_value(_, Val) -> Val.

to_list(S) when is_list(S)   -> S;
to_list(B) when is_binary(B) -> binary_to_list(B).
