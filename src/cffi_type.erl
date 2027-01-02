%% cffi_type.erl — Type registry and C struct layout engine.
%%
%% Stores struct/union/enum/typedef definitions in a named ETS table.
%% Layout (field offsets, padding, total size) is computed once at
%% definition time, from the sizes and alignments this platform's libffi
%% reports for the primitive types.
%%
%% Supported type specs:
%%
%%   Primitives  : void | int8 | uint8 | int16 | uint16 | int32 | uint32
%%               | int64 | uint64 | float | double | pointer | string | bool
%%
%%   C names     : char | schar | uchar | short | ushort | int | uint
%%               | long | ulong | longlong | ulonglong | size_t | ssize_t
%%               | intptr_t | uintptr_t | ptrdiff_t | wchar_t
%%                 — the sized primitive this platform uses; a defctype of
%%                 the same name takes precedence
%%
%%   Composites  : {array, ElemType, N}          — fixed-size C array
%%               | {ptr, PointeeType}             — typed pointer (same as pointer)
%%               | SomeName                       — named registered type
%%
%% The table is created on first use and owned by a process of its own,
%% so definitions outlive the process that made them. No OTP application
%% needs to be started.
%%
%% Errors raise {cffi, Reason}.

-module(cffi_type).

-export([
    %% Registration
    defcstruct/2,   %% (Name, [{FieldName, TypeSpec}])
    defcunion/2,    %% (Name, [{FieldName, TypeSpec}])
    defcenum/2,     %% (Name, [Atom] | [{Atom, Int}])
    defctype/2,     %% (Name, TypeSpec)   — typedef alias

    %% Query
    lookup/1,           %% Name -> TypeInfo | not_found
    resolve/1,          %% TypeSpec -> TypeSpec with typedefs followed
    is_primitive/1,     %% TypeSpec -> boolean()
    sizeof/1,           %% TypeSpec -> Bytes
    alignof/1,          %% TypeSpec -> Bytes
    field_info/2,       %% (StructName, FieldName) -> {Type, Offset} | not_found
    fields/1,           %% StructOrUnionName -> [{Name, Type, Offset}]
    enum_to_int/2,      %% (EnumName, Atom) -> integer()
    enum_to_atom/2,     %% (EnumName, Int)  -> atom() | Int
    nif_desc/1          %% TypeSpec -> NIF descriptor for a call
]).

-define(TABLE, cffi_type_registry).
-define(OWNER, cffi_type_registry_owner).
-define(PRIMS, [void, bool, int8, uint8, int16, uint16, int32, uint32,
                int64, uint64, float, double, pointer, string]).

%% -------------------------------------------------------------------------
%% Internal: ETS lifecycle
%% -------------------------------------------------------------------------

%% The table belongs to a registered process that does nothing else, so
%% it lives as long as the node. Whoever gets there first starts it.
ensure_table() ->
    case ets:whereis(?TABLE) of
        undefined -> start_owner();
        _         -> ok
    end.

start_owner() ->
    Caller = self(),
    {Pid, Ref} = spawn_monitor(fun() -> owner_init(Caller) end),
    receive
        {Pid, ready} ->
            erlang:demonitor(Ref, [flush]),
            ok;
        {'DOWN', Ref, process, Pid, _} ->
            %% Another process won the race: wait for its table.
            wait_table(100)
    end.

owner_init(Caller) ->
    try register(?OWNER, self()) of
        true ->
            _ = ets:new(?TABLE, [named_table, public, set, {read_concurrency, true}]),
            Caller ! {self(), ready},
            owner_loop()
    catch
        error:badarg -> exit(normal)
    end.

owner_loop() ->
    receive _ -> owner_loop() end.

wait_table(0) -> error({cffi, type_registry_unavailable});
wait_table(N) ->
    case ets:whereis(?TABLE) of
        undefined -> timer:sleep(1), wait_table(N - 1);
        _         -> ok
    end.

put_type(Name, Info) ->
    ensure_table(),
    ets:insert(?TABLE, {Name, Info}),
    ok.

%% -------------------------------------------------------------------------
%% Registration API
%% -------------------------------------------------------------------------

%% defcstruct(Name, [{FieldName, TypeSpec}]) -> ok
-spec defcstruct(atom(), [{atom(), term()}]) -> ok.
defcstruct(Name, Fields) when is_atom(Name), is_list(Fields), Fields =/= [] ->
    check_fields(Name, Fields),
    {Size, Align, LayoutFields} = compute_struct_layout(Fields),
    put_type(Name, {struct, Size, Align, LayoutFields}).

%% defcunion(Name, [{FieldName, TypeSpec}]) -> ok
-spec defcunion(atom(), [{atom(), term()}]) -> ok.
defcunion(Name, Fields) when is_atom(Name), is_list(Fields), Fields =/= [] ->
    check_fields(Name, Fields),
    {Size, Align, LayoutFields} = compute_union_layout(Fields),
    put_type(Name, {union, Size, Align, LayoutFields}).

%% defcenum(Name, [Atom] | [{Atom, Int}]) -> ok
-spec defcenum(atom(), list()) -> ok.
defcenum(Name, Values) when is_atom(Name), is_list(Values) ->
    Pairs = normalize_enum(Name, Values),
    ToInt  = maps:from_list(Pairs),
    ToAtom = maps:from_list([{V, K} || {K, V} <- lists:reverse(Pairs)]),
    put_type(Name, {enum, ToInt, ToAtom}).

%% defctype(Name, TypeSpec) -> ok
-spec defctype(atom(), term()) -> ok.
defctype(Name, TypeSpec) when is_atom(Name) ->
    _ = sizeof(TypeSpec),   %% the target must exist
    put_type(Name, {typedef, TypeSpec}).

check_fields(Name, Fields) ->
    lists:foreach(fun
        ({F, _}) when is_atom(F) -> ok;
        (Bad) -> error({cffi, {bad_field, Name, Bad}})
    end, Fields),
    Names = [F || {F, _} <- Fields],
    case length(lists:usort(Names)) =:= length(Names) of
        true  -> ok;
        false -> error({cffi, {duplicate_field, Name}})
    end.

%% -------------------------------------------------------------------------
%% Query API
%% -------------------------------------------------------------------------

%% lookup(Name) -> {struct, Size, Align, Fields} | {union, ...}
%%               | {enum, ToInt, ToAtom} | {typedef, Target} | not_found
%% A C type name (int, long, size_t...) not defined by the user is a
%% typedef of the sized primitive this platform uses.
-spec lookup(term()) -> term() | not_found.
lookup(Name) ->
    try ets:lookup(?TABLE, Name) of
        [{Name, Info}] -> Info;
        []             -> native(Name)
    catch
        error:badarg ->
            ensure_table(),
            lookup(Name)
    end.

native(Name) when is_atom(Name) ->
    case maps:find(Name, natives()) of
        {ok, Prim} -> {typedef, Prim};
        error      -> not_found
    end;
native(_) -> not_found.

natives() ->
    case persistent_term:get({?MODULE, natives}, undefined) of
        undefined ->
            M = maps:from_list(cffi_nif:native_types()),
            persistent_term:put({?MODULE, natives}, M),
            M;
        M -> M
    end.

%% Primitive {Size, Align}, as libffi lays them out on this platform.
prim_info(T) ->
    Info = case persistent_term:get({?MODULE, prims}, undefined) of
        undefined ->
            M = maps:from_list([{P, cffi_nif:type_info(P)} || P <- ?PRIMS]),
            persistent_term:put({?MODULE, prims}, M),
            M;
        M -> M
    end,
    maps:get(T, Info, undefined).

-spec is_primitive(term()) -> boolean().
is_primitive(T) -> lists:member(T, ?PRIMS).

%% resolve(TypeSpec) -> TypeSpec with typedef chains followed.
-spec resolve(term()) -> term().
resolve(T) -> resolve(T, 32).

resolve(T, 0) -> error({cffi, {typedef_loop, T}});
resolve(T, N) when is_atom(T) ->
    case is_primitive(T) of
        true -> T;
        false ->
            case lookup(T) of
                {typedef, Inner} -> resolve(Inner, N - 1);
                _                -> T
            end
    end;
resolve(T, _) -> T.

%% sizeof(TypeSpec) -> non_neg_integer()
-spec sizeof(term()) -> non_neg_integer().
sizeof({array, T, N}) when is_integer(N), N >= 0 -> sizeof(T) * N;
sizeof({ptr, _}) -> sizeof(pointer);
sizeof(T) when is_atom(T) ->
    case prim_info(T) of
        {S, _} -> S;
        undefined ->
            case lookup(T) of
                {struct,  S, _, _} -> S;
                {union,   S, _, _} -> S;
                {typedef, Target}  -> sizeof(Target);
                {enum, _, _}       -> sizeof(int32);  %% enums are int32
                not_found          -> error({cffi, {unknown_type, T}})
            end
    end;
sizeof(T) -> error({cffi, {bad_type, T}}).

%% alignof(TypeSpec) -> pos_integer()
-spec alignof(term()) -> pos_integer().
alignof({array, T, _N}) -> alignof(T);
alignof({ptr, _})       -> alignof(pointer);
alignof(T) when is_atom(T) ->
    case prim_info(T) of
        {_, A} -> A;
        undefined ->
            case lookup(T) of
                {struct,  _, A, _} -> A;
                {union,   _, A, _} -> A;
                {typedef, Target}  -> alignof(Target);
                {enum, _, _}       -> alignof(int32);
                not_found          -> error({cffi, {unknown_type, T}})
            end
    end;
alignof(T) -> error({cffi, {bad_type, T}}).

%% field_info(StructOrUnionName, FieldName) -> {TypeSpec, Offset} | not_found
-spec field_info(atom(), atom()) -> {term(), non_neg_integer()} | not_found.
field_info(TypeName, FieldName) ->
    case lookup(resolve(TypeName)) of
        {struct, _, _, Fields} -> find_field(Fields, FieldName);
        {union,  _, _, Fields} -> find_field(Fields, FieldName);
        _                      -> not_found
    end.

%% fields(StructOrUnionName) -> [{FieldName, TypeSpec, Offset}]
-spec fields(atom()) -> [{atom(), term(), non_neg_integer()}].
fields(TypeName) ->
    case lookup(resolve(TypeName)) of
        {struct, _, _, Fields} -> Fields;
        {union,  _, _, Fields} -> Fields;
        _ -> error({cffi, {not_a_struct, TypeName}})
    end.

%% enum_to_int(EnumName, Atom | Int) -> integer()
-spec enum_to_int(atom(), atom() | integer()) -> integer().
enum_to_int(EnumName, Value) ->
    ToInt = enum_map(EnumName, 2),
    case Value of
        N when is_integer(N) -> N;
        A ->
            case maps:find(A, ToInt) of
                {ok, V} -> V;
                error   -> error({bad_enum_value, EnumName, A})
            end
    end.

%% enum_to_atom(EnumName, Int) -> atom() | Int
-spec enum_to_atom(atom(), integer()) -> atom() | integer().
enum_to_atom(EnumName, Int) ->
    maps:get(Int, enum_map(EnumName, 3), Int).

enum_map(EnumName, Elem) ->
    case lookup(resolve(EnumName)) of
        {enum, _, _} = E -> element(Elem, E);
        _ -> error({cffi, {not_an_enum, EnumName}})
    end.

%% nif_desc(TypeSpec) -> the NIF's descriptor for a value of this type in a
%% call: a primitive atom, or {struct, [Desc]} for a struct by value.
%% Arrays are passed as pointers, as in C.
-spec nif_desc(term()) -> atom() | {struct, list()}.
nif_desc({array, _, _}) -> pointer;
nif_desc({ptr, _})      -> pointer;
nif_desc(T) when is_atom(T) ->
    case is_primitive(T) of
        true -> T;
        false ->
            case lookup(T) of
                {typedef, Inner}       -> nif_desc(Inner);
                {enum, _, _}           -> int32;
                {struct, _, _, Fields} -> {struct, struct_elems(Fields)};
                {union, _, _, _}       -> error({cffi, {unsupported, {union_by_value, T}}});
                not_found              -> error({cffi, {unknown_type, T}})
            end
    end;
nif_desc(T) -> error({cffi, {bad_type, T}}).

%% Struct members for libffi: nested structs stay nested, arrays become
%% repeated elements.
struct_elems(Fields) ->
    lists:flatmap(fun({_, FType, _}) -> member_desc(FType) end, Fields).

member_desc({array, T, N}) -> lists:append(lists:duplicate(N, member_desc(T)));
member_desc(T) -> [nif_desc(T)].

%% -------------------------------------------------------------------------
%% Layout computation
%% -------------------------------------------------------------------------

compute_struct_layout(Fields) ->
    {FinalOff, MaxAlign, RevFields} =
        lists:foldl(fun({FName, FType}, {Off, MA, Acc}) ->
            FAlign = alignof(FType),
            FSize  = sizeof(FType),
            AlignedOff = align_up(Off, FAlign),
            {AlignedOff + FSize, max(MA, FAlign), [{FName, FType, AlignedOff} | Acc]}
        end, {0, 1, []}, Fields),
    TotalSize = align_up(FinalOff, MaxAlign),
    {TotalSize, MaxAlign, lists:reverse(RevFields)}.

compute_union_layout(Fields) ->
    {MaxSize, MaxAlign, RevFields} =
        lists:foldl(fun({FName, FType}, {MS, MA, Acc}) ->
            {max(MS, sizeof(FType)), max(MA, alignof(FType)),
             [{FName, FType, 0} | Acc]}
        end, {0, 1, []}, Fields),
    TotalSize = align_up(MaxSize, MaxAlign),
    {TotalSize, MaxAlign, lists:reverse(RevFields)}.

%% -------------------------------------------------------------------------
%% Helpers
%% -------------------------------------------------------------------------

align_up(N, 1) -> N;
align_up(N, A) -> (N + A - 1) band (bnot (A - 1)).

find_field([], _) -> not_found;
find_field([{Name, Type, Offset} | _], Name) -> {Type, Offset};
find_field([_ | Rest], Name) -> find_field(Rest, Name).

normalize_enum(Name, Values) ->
    {Pairs, _} = lists:mapfoldl(
        fun(A, I) when is_atom(A)                     -> {{A, I}, I + 1};
           ({A, V}, _I) when is_atom(A), is_integer(V) -> {{A, V}, V + 1};
           (Bad, _) -> error({cffi, {bad_enum_entry, Name, Bad}})
        end, 0, Values),
    Pairs.
