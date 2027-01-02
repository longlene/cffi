%% cffi_nif_SUITE.erl — Common Test suite for NIF mode (cffi / cffi_nif).
%%
%% Covers:
%%   t_load            — cffi:load/1, bad path
%%   t_call_math       — cffi:call/4 with libm (sqrt, pow, floor)
%%   t_call_void       — void return type
%%   t_alloc_rw        — alloc/free, read/write for all integer/float types
%%   t_ptr_null        — null/0, is_null/1, ptr_add/2
%%   t_read_write_bytes — read_bytes/write_bytes round-trip
%%   t_typedef         — defctype / typedef alias resolution in calls
%%   t_enum            — defcenum, read/write enum atoms, bad atom error
%%   t_struct          — defcstruct, field layout, struct_read/write, struct_to_map
%%   t_union           — defcunion, overlapping fields
%%   t_nested_struct   — struct with a struct field
%%   t_array           — array_read/write, array_ptr
%%   t_with_alloc      — with_alloc/2,3 scope management
%%   t_callback        — C→Erlang callback via cffi_callback (qsort)
%%   t_varargs         — cffi:call_va/5 with snprintf
%%   t_bounds          — accesses outside an allocation fail as errors
%%   t_use_after_free  — derived pointers see free/1 and keep their root alive
%%   t_callback_return_badarg — callback_return refuses anything but a call
%%   t_callback_after_free    — a freed callback returns 0, C isn't blocked
%%   t_callback_server_dies   — the server dying mid-call releases C
%%   t_struct_by_value — structs passed and returned by value (div, inet_ntoa)
%%   t_array_field     — array fields read as lists, write from lists
%%   t_nested_map      — struct_to_map/map_to_struct round-trip nested structs
%%   t_layout          — the layout engine agrees with libffi
%%   t_bind            — bind/call_fn, scheduler options, library kept alive
%%   t_native_types    — int, long, size_t... have this platform's sizes
%%   t_registry_owner  — types outlive the process that defined them
%%   t_errors          — memory errors raise {cffi, _}; null is a pointer
%%   t_string_nul      — a string with a NUL byte is refused, not truncated
%%   t_concurrent_free — free/1 racing readers never crashes the VM
%%   t_callback_arity  — a fun of the wrong arity is refused at new/3
%%   t_parse_transform — generated wrappers, composite types, line numbers

-module(cffi_nif_SUITE).
-compile([export_all, nowarn_export_all]).
-include_lib("common_test/include/ct.hrl").

all() ->
    [t_load, t_call_math, t_call_void, t_alloc_rw,
     t_ptr_null, t_read_write_bytes,
     t_typedef, t_enum, t_struct, t_union, t_nested_struct,
     t_array, t_with_alloc, t_callback, t_varargs,
     t_bounds, t_use_after_free, t_callback_return_badarg,
     t_callback_after_free, t_callback_server_dies,
     t_struct_by_value, t_array_field, t_nested_map, t_layout, t_bind,
     t_native_types, t_registry_owner, t_errors, t_string_nul,
     t_concurrent_free, t_callback_arity, t_parse_transform].

init_per_suite(Config) -> Config.
end_per_suite(_Config) -> ok.

%% The cffi_type ETS table is owned by the process that creates it.
%% CT runs init_per_testcase and the test case function in the SAME
%% process, so types registered here are visible throughout the case.
init_per_testcase(_TC, Config) ->
    _ = cffi:defctype(my_double, double),
    _ = cffi:defctype(real, my_double),
    _ = cffi:defcenum(color, [red, green, blue]),
    _ = cffi:defcstruct(point2d, [{x, double}, {y, double}]),
    _ = cffi:defcunion(int_or_float, [{i, int32}, {f, float}]),
    _ = cffi:defcstruct(rect, [{tl, point2d}, {br, point2d}]),
    Config.

end_per_testcase(_TC, _Config) -> ok.

%% -------------------------------------------------------------------------
%% t_load
%% -------------------------------------------------------------------------

t_load(_Config) ->
    {ok, Lib} = cffi:load(libname(libm)),
    true = is_reference(Lib),
    {error, _} = cffi:load("/no/such/lib.so").

%% -------------------------------------------------------------------------
%% t_call_math — primitive calls against libm
%% -------------------------------------------------------------------------

t_call_math(_Config) ->
    {ok, Lib} = cffi:load(libname(libm)),
    {ok, 2.0} = cffi:call(Lib, "sqrt",  double, [{double, 4.0}]),
    {ok, 8.0} = cffi:call(Lib, "pow",   double, [{double, 2.0}, {double, 3.0}]),
    {ok, 3.0} = cffi:call(Lib, "floor", double, [{double, 3.7}]),
    {error, {not_found, _}} = cffi:call(Lib, "no_such_fn", double, []).

%% -------------------------------------------------------------------------
%% t_call_void — void return: cffi:call always returns {ok, Val};
%%               for void functions Val is the atom ok.
%% -------------------------------------------------------------------------

t_call_void(_Config) ->
    {ok, Libc} = cffi:load(libname(libc)),
    %% malloc → valid pointer
    {ok, Ptr} = cffi:call(Libc, "malloc", pointer, [{uint64, 16}]),
    false = cffi:is_null(Ptr),
    %% free the pointer via libc's free; void return → {ok, ok}
    {ok, ok} = cffi:call(Libc, "free", void, [{pointer, Ptr}]).

%% -------------------------------------------------------------------------
%% t_alloc_rw — read/write for every primitive type
%% -------------------------------------------------------------------------

t_alloc_rw(_Config) ->
    Cases = [
        {int8,   -42},
        {uint8,  200},
        {int16,  -1000},
        {uint16, 60000},
        {int32,  -100000},
        {uint32, 3000000000},
        {int64,  -9000000000000},
        {uint64, 18000000000000000000},
        {float,  1.5},    %% exact in float32
        {double, 3.14159265358979}
    ],
    lists:foreach(fun({Type, Val}) ->
        Ptr = cffi:alloc(8),
        ok  = cffi:write(Ptr, Type, Val),
        Got = cffi:read(Ptr, Type),
        case Type of
            float  -> true = abs(Got - Val) < 1.0e-5;
            double -> true = abs(Got - Val) < 1.0e-10;
            _      -> Got = Val
        end,
        cffi:free(Ptr)
    end, Cases).

%% -------------------------------------------------------------------------
%% t_ptr_null
%% -------------------------------------------------------------------------

t_ptr_null(_Config) ->
    Null  = cffi:null(),
    true  = cffi:is_null(Null),
    Ptr   = cffi:alloc(8),
    false = cffi:is_null(Ptr),
    Ptr2  = cffi:ptr_add(Ptr, 4),
    false = cffi:is_null(Ptr2),
    cffi:free(Ptr).

%% -------------------------------------------------------------------------
%% t_read_write_bytes
%% -------------------------------------------------------------------------

t_read_write_bytes(_Config) ->
    Data = <<"hello, world!">>,
    Ptr  = cffi:alloc(byte_size(Data)),
    ok   = cffi:write_bytes(Ptr, Data),
    Data = cffi:read_bytes(Ptr, byte_size(Data)),
    cffi:free(Ptr).

%% -------------------------------------------------------------------------
%% t_typedef — typedef aliases are transparent in call/read/write
%% -------------------------------------------------------------------------

t_typedef(_Config) ->
    %% Types defined in init_per_suite: my_double → double, real → my_double
    {ok, Lib} = cffi:load(libname(libm)),
    {ok, 2.0} = cffi:call(Lib, "sqrt", real, [{real, 4.0}]),
    Ptr = cffi:alloc(8),
    ok  = cffi:write(Ptr, real, 1.5),
    1.5 = cffi:read(Ptr, real),
    cffi:free(Ptr).

%% -------------------------------------------------------------------------
%% t_enum — defcenum, atom↔int marshaling
%% -------------------------------------------------------------------------

t_enum(_Config) ->
    %% color enum defined in init_per_suite
    Ptr = cffi:alloc(4),
    ok    = cffi:write(Ptr, color, green),
    green = cffi:read(Ptr, color),
    %% Integer write, atom read back
    ok   = cffi:write(Ptr, color, 2),
    blue = cffi:read(Ptr, color),
    %% Bad atom → error/1 raised
    {bad_enum_value, color, purple} = raised(fun() -> cffi:write(Ptr, color, purple) end),
    cffi:free(Ptr).

%% -------------------------------------------------------------------------
%% t_struct — layout, field access, struct_to_map / map_to_struct
%% -------------------------------------------------------------------------

t_struct(_Config) ->
    %% point2d defined in init_per_suite
    16 = cffi:type_size(point2d),
    8  = cffi:align_of(point2d),

    Ptr = cffi:alloc_struct(point2d),
    ok  = cffi:struct_write(Ptr, point2d, x, 1.5),
    ok  = cffi:struct_write(Ptr, point2d, y, 2.5),
    1.5 = cffi:struct_read(Ptr, point2d, x),
    2.5 = cffi:struct_read(Ptr, point2d, y),

    #{x := 1.5, y := 2.5} = cffi:struct_to_map(Ptr, point2d),

    ok   = cffi:map_to_struct(Ptr, point2d, #{x => 0.0, y => -1.0}),
    X0   = cffi:struct_read(Ptr, point2d, x),
    true = abs(X0) < 1.0e-15,
    -1.0 = cffi:struct_read(Ptr, point2d, y),
    cffi:free(Ptr).

%% -------------------------------------------------------------------------
%% t_union — overlapping fields share the same address
%% -------------------------------------------------------------------------

t_union(_Config) ->
    %% int_or_float defined in init_per_suite
    4 = cffi:type_size(int_or_float),
    Ptr = cffi:alloc(4),
    ok = cffi:struct_write(Ptr, int_or_float, i, 42),
    42 = cffi:struct_read(Ptr, int_or_float, i),
    cffi:free(Ptr).

%% -------------------------------------------------------------------------
%% t_nested_struct — struct with a struct-typed field
%% -------------------------------------------------------------------------

t_nested_struct(_Config) ->
    %% rect defined in init_per_suite; depends on point2d
    32 = cffi:type_size(rect),    %% 2 × point2d(16)

    Ptr   = cffi:alloc_struct(rect),
    TlPtr = cffi:field_ptr(Ptr, rect, tl),
    BrPtr = cffi:field_ptr(Ptr, rect, br),

    ok = cffi:struct_write(TlPtr, point2d, x, 0.0),
    ok = cffi:struct_write(TlPtr, point2d, y, 0.0),
    ok = cffi:struct_write(BrPtr, point2d, x, 10.0),
    ok = cffi:struct_write(BrPtr, point2d, y, 20.0),

    10.0 = cffi:struct_read(BrPtr, point2d, x),
    20.0 = cffi:struct_read(BrPtr, point2d, y),
    cffi:free(Ptr).

%% -------------------------------------------------------------------------
%% t_array — array_ptr/read/write
%% -------------------------------------------------------------------------

t_array(_Config) ->
    N   = 5,
    Ptr = cffi:alloc_type(int32, N),
    lists:foreach(fun(I) ->
        ok = cffi:array_write(Ptr, int32, I, I * I)
    end, lists:seq(0, N - 1)),
    Squares = [cffi:array_read(Ptr, int32, I) || I <- lists:seq(0, N - 1)],
    [0, 1, 4, 9, 16] = Squares,
    cffi:free(Ptr).

%% -------------------------------------------------------------------------
%% t_with_alloc — scoped allocation; pointer freed after block
%% -------------------------------------------------------------------------

t_with_alloc(_Config) ->
    12345 = cffi:with_alloc(8, fun(Ptr) ->
        ok = cffi:write(Ptr, int64, 12345),
        cffi:read(Ptr, int64)
    end),
    3.0 = cffi:with_alloc(double, 3, fun(Ptr) ->
        [cffi:array_write(Ptr, double, I, float(I)) || I <- [0, 1, 2]],
        lists:sum([cffi:array_read(Ptr, double, I) || I <- [0, 1, 2]])
    end).

%% -------------------------------------------------------------------------
%% t_callback — C→Erlang callback: qsort with a comparator
%% -------------------------------------------------------------------------

t_callback(_Config) ->
    {ok, Libc} = cffi:load(libname(libc)),

    Vals = [5, 3, 8, 1, 2],
    N    = length(Vals),
    Arr  = cffi:alloc_type(int32, N),
    lists:foreach(fun({I, V}) -> cffi:array_write(Arr, int32, I, V)
                  end, lists:zip(lists:seq(0, N - 1), Vals)),

    %% Comparator: (const void*, const void*) → int  (pointers to int32)
    {ok, Cb} = cffi_callback:new(int32, [pointer, pointer],
        fun(PA, PB) ->
            A = cffi:read(PA, int32),
            B = cffi:read(PB, int32),
            if A < B -> -1; A > B -> 1; true -> 0 end
        end),
    FnPtr = cffi_callback:func_ptr(Cb),

    {ok, ok} = cffi:call(Libc, "qsort", void,
                   [{pointer, Arr},
                    {uint64,  N},
                    {uint64,  4},     %% sizeof(int32)
                    {pointer, FnPtr}]),

    Sorted = [cffi:array_read(Arr, int32, I) || I <- lists:seq(0, N - 1)],
    [1, 2, 3, 5, 8] = Sorted,

    cffi_callback:free(Cb),
    cffi:free(Arr).

%% -------------------------------------------------------------------------
%% t_varargs — cffi:call_va/5 with snprintf
%% -------------------------------------------------------------------------

t_varargs(_Config) ->
    {ok, Libc} = cffi:load(libname(libc)),
    Buf = cffi:alloc(64),

    {ok, 2} = cffi:call_va(Libc, "snprintf", int32, 3,
                  [{pointer, Buf}, {uint64, 64}, {string, "%d"}, {int32, 42}]),
    <<"42">> = trim_nul(cffi:read_bytes(Buf, 3)),

    {ok, 4} = cffi:call_va(Libc, "snprintf", int32, 3,
                  [{pointer, Buf}, {uint64, 64}, {string, "%.2f"}, {double, 3.14}]),
    <<"3.14">> = trim_nul(cffi:read_bytes(Buf, 5)),

    {ok, 5} = cffi:call_va(Libc, "snprintf", int32, 3,
                  [{pointer, Buf}, {uint64, 64}, {string, "%d+%d=%d"},
                   {int32, 1}, {int32, 2}, {int32, 3}]),
    <<"1+2=3">> = trim_nul(cffi:read_bytes(Buf, 6)),

    cffi:free(Buf).

%% -------------------------------------------------------------------------
%% t_bounds — every access is checked against the allocation's size
%% -------------------------------------------------------------------------

t_bounds(_Config) ->
    P = cffi:alloc(16),
    out_of_bounds = cerr(fun() -> cffi:write_bytes(P, binary:copy(<<"A">>, 17)) end),
    ok = cffi:write_bytes(P, binary:copy(<<"A">>, 16)),
    out_of_bounds = cerr(fun() -> cffi:read_bytes(P, 17) end),
    16 = byte_size(cffi:read_bytes(P, 16)),
    %% No NUL inside the allocation: the string would run past its end
    out_of_bounds = cerr(fun() -> cffi:read(P, string) end),
    P12 = cffi:ptr_add(P, 12),
    out_of_bounds = cerr(fun() -> cffi:read(P12, int64) end),
    out_of_bounds = cerr(fun() -> cffi:write(P12, int64, 1) end),
    ok = cffi:write(P12, int32, 7),
    7 = cffi:read(P12, int32),
    out_of_bounds = cerr(fun() -> cffi:read(cffi:ptr_add(P, 16), int8) end),
    out_of_bounds = cerr(fun() -> cffi:read(cffi:ptr_add(P, -1), int8) end),
    out_of_bounds = cerr(fun() -> cffi:read_bytes(cffi:ptr_add(P, 8), 9) end),
    out_of_bounds = cerr(fun() -> cffi:write(P12, string, <<"abcd">>) end),
    ok = cffi:write(P12, string, <<"abc">>),
    <<"abc">> = cffi:read(P12, string),
    %% Array and struct helpers go through the same checks
    out_of_bounds = cerr(fun() -> cffi:array_read(P, int32, 4) end),
    ok = cffi:free(P).

%% -------------------------------------------------------------------------
%% t_use_after_free — a pointer derived with ptr_add shares its root's fate
%% -------------------------------------------------------------------------

t_use_after_free(_Config) ->
    {ok, Libc} = cffi:load(libname(libc)),
    P = cffi:alloc(16),
    Q = cffi:ptr_add(P, 8),
    ok = cffi:write(Q, int64, 42),
    ok = cffi:free(P),
    freed = cerr(fun() -> cffi:read(Q, int64) end),
    freed = cerr(fun() -> cffi:write(Q, int64, 1) end),
    freed = cerr(fun() -> cffi:read_bytes(Q, 1) end),
    freed = cerr(fun() -> cffi:read(P, int64) end),
    freed = cerr(fun() -> cffi:free(P) end),
    not_owner = cerr(fun() -> cffi:free(cffi:ptr_add(cffi:alloc(8), 0)) end),
    %% A freed pointer is not passed to C
    {error, {bad_type, _}} = cffi:call(Libc, "strlen", uint64, [{pointer, Q}]),
    %% Only the derived pointer survives: it keeps the allocation alive
    R = derived_only(),
    erlang:garbage_collect(),
    123 = cffi:read(R, int32).

derived_only() ->
    P = cffi:alloc(8),
    ok = cffi:write(P, int32, 123),
    cffi:ptr_add(P, 0).

%% -------------------------------------------------------------------------
%% t_callback_return_badarg — an integer is not a callback call
%% -------------------------------------------------------------------------

t_callback_return_badarg(_Config) ->
    badarg = raised(fun() -> cffi_nif:callback_return(12345, 0) end),
    Ptr = cffi:alloc(8),
    badarg = raised(fun() -> cffi_nif:callback_return(Ptr, 0) end).

raised(F) ->
    try F() of R -> {returned, R} catch error:E -> E end.

%% The reason of a {cffi, Reason} error raised by F.
cerr(F) ->
    try F() of R -> {returned, R} catch error:{cffi, Reason} -> Reason end.

%% -------------------------------------------------------------------------
%% t_callback_after_free — C calling a freed callback gets 0 at once
%% -------------------------------------------------------------------------

t_callback_after_free(_Config) ->
    {ok, Cb} = cffi_callback:new(int32, [pointer, pointer], fun(_, _) -> 1 end),
    ok = cffi_callback:free(Cb),
    timer:sleep(50),
    ok = qsort_within(Cb, 5000).

%% -------------------------------------------------------------------------
%% t_callback_server_dies — the server dying mid-call releases the C caller
%% -------------------------------------------------------------------------

t_callback_server_dies(_Config) ->
    {ok, Cb} = cffi_callback:new(int32, [pointer, pointer],
                   fun(_, _) -> exit(self(), kill) end),
    %% The server is linked to us: don't die with it
    process_flag(trap_exit, true),
    ok = qsort_within(Cb, 5000).

qsort_within(Cb, Timeout) ->
    {ok, Libc} = cffi:load(libname(libc)),
    Arr = cffi:alloc_type(int32, 3),
    Self = self(),
    Pid = spawn(fun() ->
        Self ! {qsort, self(),
                cffi:call(Libc, "qsort", void,
                          [{pointer, Arr}, {uint64, 3}, {uint64, 4},
                           {pointer, cffi_callback:func_ptr(Cb)}])}
    end),
    receive {qsort, Pid, {ok, ok}} -> ok
    after Timeout -> ct:fail(qsort_blocked)
    end.

%% -------------------------------------------------------------------------
%% t_struct_by_value — div_t div(int, int); char *inet_ntoa(struct in_addr)
%% -------------------------------------------------------------------------

t_struct_by_value(_Config) ->
    {ok, Libc} = cffi:load(libname(libc)),
    cffi:defcstruct(div_t, [{quot, int}, {'rem', int}]),
    {ok, D} = cffi:call(Libc, "div", div_t, [{int, 17}, {int, 5}]),
    #{quot := 3, 'rem' := 2} = cffi:struct_to_map(D, div_t),
    {ok, D2} = cffi:call(Libc, "div", div_t, [{int, -7}, {int, 2}]),
    #{quot := -3, 'rem' := -1} = cffi:struct_to_map(D2, div_t),

    cffi:defcstruct(in_addr, [{s_addr, uint32}]),
    <<Addr:32/native>> = <<127, 0, 0, 1>>,
    %% As a map, as a pointer to the struct, as its bytes
    {ok, <<"127.0.0.1">>} = cffi:call(Libc, "inet_ntoa", string,
                                      [{in_addr, #{s_addr => Addr}}]),
    P = cffi:alloc_struct(in_addr),
    ok = cffi:write(P, in_addr, #{s_addr => Addr}),
    {ok, <<"127.0.0.1">>} = cffi:call(Libc, "inet_ntoa", string, [{in_addr, P}]),
    {ok, <<"10.0.0.2">>} = cffi:call(Libc, "inet_ntoa", string,
                                     [{in_addr, <<10, 0, 0, 2>>}]),
    %% Wrong size, unions: refused
    {bad_value, in_addr, _} = cerr(fun() ->
        cffi:call(Libc, "inet_ntoa", string, [{in_addr, <<1, 2, 3>>}])
    end),
    {unsupported, _} = cerr(fun() ->
        cffi:defcunion(u4, [{i, int32}, {f, float}]),
        cffi:call(Libc, "abs", int, [{u4, <<0:32>>}])
    end),
    {ok, Div} = cffi:bind(Libc, "div", div_t, [int, int]),
    {ok, D3} = cffi:call_fn(Div, [9, 4]),
    #{quot := 2, 'rem' := 1} = cffi:struct_to_map(D3, div_t).

%% -------------------------------------------------------------------------
%% t_array_field — arrays inside structs
%% -------------------------------------------------------------------------

t_array_field(_Config) ->
    cffi:defcstruct(with_arr, [{n, int32}, {a, {array, int32, 4}}, {tag, uint8}]),
    24 = cffi:type_size(with_arr),
    P = cffi:alloc_struct(with_arr),
    ok = cffi:map_to_struct(P, with_arr, #{n => 4, a => [1, 2, 3, 4], tag => 9}),
    #{n := 4, a := [1, 2, 3, 4], tag := 9} = cffi:struct_to_map(P, with_arr),
    %% read of an array field: a pointer to its first element
    A = cffi:struct_read(P, with_arr, a),
    3 = cffi:array_read(A, int32, 2),
    out_of_bounds = cerr(fun() -> cffi:array_read(A, int32, 6) end),
    ok = cffi:struct_write(P, with_arr, a, [7, 8]),
    [7, 8, 3, 4] = maps:get(a, cffi:struct_to_map(P, with_arr)),
    {bad_value, _, _} = cerr(fun() -> cffi:struct_write(P, with_arr, a, [1, 2, 3, 4, 5]) end).

%% -------------------------------------------------------------------------
%% t_nested_map — nested structs as nested maps, both ways
%% -------------------------------------------------------------------------

t_nested_map(_Config) ->
    P = cffi:alloc_struct(rect),
    M = #{tl => #{x => 1.0, y => 2.0}, br => #{x => 3.0, y => 4.0}},
    ok = cffi:map_to_struct(P, rect, M),
    M = cffi:struct_to_map(P, rect),
    ok = cffi:map_to_struct(P, rect, #{br => #{y => 9.0}}),
    #{br := #{x := 3.0, y := 9.0}} = cffi:struct_to_map(P, rect),
    {unknown_fields, rect, [bogus]} =
        cerr(fun() -> cffi:map_to_struct(P, rect, #{bogus => 1}) end).

%% -------------------------------------------------------------------------
%% t_layout — sizes and alignments match libffi for mixed structs
%% -------------------------------------------------------------------------

t_layout(_Config) ->
    Defs = [{l1, [{a, int8}, {b, double}, {c, int8}]},
            {l2, [{a, int16}, {b, int8}, {c, int32}, {d, int8}]},
            {l3, [{a, float}, {b, pointer}, {c, {array, int8, 3}}]},
            {l4, [{a, int8}, {b, l1}, {c, int16}]},
            {l5, [{a, char}, {b, long}, {c, size_t}, {d, short}]}],
    lists:foreach(fun({Name, Fields}) ->
        ok = cffi:defcstruct(Name, Fields),
        {Size, Align} = cffi_nif:type_info(cffi_type:nif_desc(Name)),
        {Name, Size, Align} = {Name, cffi:type_size(Name), cffi:align_of(Name)}
    end, Defs).

%% -------------------------------------------------------------------------
%% t_bind — bound functions
%% -------------------------------------------------------------------------

t_bind(_Config) ->
    {ok, Libm} = cffi:load(libname(libm)),
    {ok, Sqrt} = cffi:bind(Libm, "sqrt", double, [double]),
    {ok, 3.0} = cffi:call_fn(Sqrt, [9.0]),
    {error, {bad_arity, 1, 2}} = cffi:call_fn(Sqrt, [1.0, 2.0]),
    {error, {bad_type, _}} = cffi:call_fn(Sqrt, [foo]),
    {ok, Pow} = cffi:bind(Libm, "pow", double, [double, double], [{scheduler, normal}]),
    {ok, 8.0} = cffi:call_fn(Pow, [2.0, 3.0]),
    {ok, Floor} = cffi:bind(Libm, "floor", double, [real], [{scheduler, dirty_io}]),
    {ok, 3.0} = cffi:call_fn(Floor, [3.7]),
    {error, {not_found, _}} = cffi:bind(Libm, "no_such_fn", double, []),
    %% Enums convert both ways
    {ok, Libc} = cffi:load(libname(libc)),
    {ok, Abs} = cffi:bind(Libc, "abs", color, [int]),
    {ok, blue} = cffi:call_fn(Abs, [-2]),
    %% Variadic
    Buf = cffi:alloc(32),
    {ok, Snp} = cffi:bind(Libc, "snprintf", int, [pointer, size_t, string, int, double],
                          [{variadic, 3}]),
    {ok, 6} = cffi:call_fn(Snp, [Buf, 32, "%d %.1f", 42, 2.5]),
    <<"42 2.5">> = cffi:read(Buf, string),
    %% The bound function keeps the library loaded
    Fn = bound_only(),
    erlang:garbage_collect(),
    {ok, 2.0} = cffi:call_fn(Fn, [4.0]).

bound_only() ->
    {ok, Libm} = cffi:load(libname(libm)),
    {ok, Fn} = cffi:bind(Libm, "sqrt", double, [double]),
    Fn.

%% -------------------------------------------------------------------------
%% t_native_types — C type names
%% -------------------------------------------------------------------------

t_native_types(_Config) ->
    4 = cffi:type_size(int),
    2 = cffi:type_size(short),
    1 = cffi:type_size(char),
    P = cffi:type_size(pointer),
    P = cffi:type_size(size_t),
    P = cffi:type_size(intptr_t),
    true = lists:member(cffi:type_size(long), [4, 8]),
    {ok, Libc} = cffi:load(libname(libc)),
    {ok, 5} = cffi:call(Libc, "abs", int, [{int, -5}]),
    {ok, 5} = cffi:call(Libc, "labs", long, [{long, -5}]),
    {ok, 3} = cffi:call(Libc, "strlen", size_t, [{string, <<"abc">>}]).

%% -------------------------------------------------------------------------
%% t_registry_owner — a type defined in a short-lived process stays
%% -------------------------------------------------------------------------

t_registry_owner(_Config) ->
    Self = self(),
    Pids = [spawn(fun() ->
                cffi:defctype(list_to_atom("tmp_type_" ++ integer_to_list(I)), int32),
                Self ! {defined, self()}
            end) || I <- lists:seq(1, 20)],
    [receive {defined, Pid} -> ok after 5000 -> ct:fail(timeout) end || Pid <- Pids],
    timer:sleep(50),
    [4 = cffi:type_size(list_to_atom("tmp_type_" ++ integer_to_list(I)))
     || I <- lists:seq(1, 20)].

%% -------------------------------------------------------------------------
%% t_errors — one error convention
%% -------------------------------------------------------------------------

t_errors(_Config) ->
    null = cerr(fun() -> cffi:read(null, int32) end),
    null = cerr(fun() -> cffi:read(cffi:null(), int32) end),
    null = cerr(fun() -> cffi:ptr_add(cffi:null(), 4) end),
    true = cffi:is_null(null),
    true = cffi:is_null(cffi:null()),
    {unknown_type, nope} = cerr(fun() -> cffi:read(cffi:alloc(8), nope) end),
    {bad_arg, foo} = cerr(fun() -> cffi:write(cffi:alloc(8), int32, foo) end),
    {not_an_enum, point2d} = cerr(fun() -> cffi_type:enum_to_int(point2d, x) end),
    {bad_enum_entry, e1, "x"} = cerr(fun() -> cffi:defcenum(e1, [a, "x"]) end),
    {duplicate_field, d1} = cerr(fun() -> cffi:defcstruct(d1, [{a, int8}, {a, int8}]) end),
    %% A pointer C returns as NULL is the atom null and works as a pointer
    {ok, Libc} = cffi:load(libname(libc)),
    {ok, null} = cffi:call(Libc, "getenv", pointer, [{string, <<"CFFI_SURELY_UNSET">>}]),
    {ok, ok} = cffi:call(Libc, "free", void, [{pointer, null}]).

%% -------------------------------------------------------------------------
%% t_string_nul — embedded NUL bytes would silently cut the string
%% -------------------------------------------------------------------------

t_string_nul(_Config) ->
    {ok, Libc} = cffi:load(libname(libc)),
    {ok, 1} = cffi:call(Libc, "strlen", size_t, [{string, <<"a">>}]),
    {error, {bad_type, _}} = cffi:call(Libc, "strlen", size_t, [{string, <<"a", 0, "b">>}]).

%% -------------------------------------------------------------------------
%% t_concurrent_free — readers racing free/1 get a value or {cffi, freed}
%% -------------------------------------------------------------------------

t_concurrent_free(_Config) ->
    lists:foreach(fun(_) ->
        P = cffi:alloc(4096),
        Q = cffi:ptr_add(P, 100),
        Self = self(),
        Readers = [spawn(fun() ->
            R = [try cffi:read_bytes(Q, 1000), ok
                 catch error:{cffi, freed} -> freed end
                 || _ <- lists:seq(1, 200)],
            Self ! {done, self(), lists:usort(R)}
        end) || _ <- lists:seq(1, 4)],
        timer:sleep(1),
        ok = cffi:free(P),
        [receive {done, R, _} -> ok after 10000 -> ct:fail(timeout) end || R <- Readers]
    end, lists:seq(1, 20)).

%% -------------------------------------------------------------------------
%% t_callback_arity
%% -------------------------------------------------------------------------

t_callback_arity(_Config) ->
    {bad_arity, 2, _} = cerr(fun() ->
        cffi_callback:new(int32, [pointer, pointer], fun(_) -> 0 end)
    end).

%% -------------------------------------------------------------------------
%% t_parse_transform — a module built with cffi_transform
%% -------------------------------------------------------------------------

t_parse_transform(_Config) ->
    Src = io_lib:format(
        "-module(cffi_pt_example).~n"
        "-compile({parse_transform, cffi_transform}).~n"
        "-cffi_lib(~p).~n"
        "-cffi_fun({abs, int, [int]}).~n"
        "-cffi_fun({{c_strlen, \"strlen\"}, size_t, [string]}).~n"
        "-cffi_fun({{c_div, \"div\"}, div_t, [int, int]}).~n"
        "-cffi_fun({getenv, {ptr, char}, [string], [{scheduler, normal}]}).~n"
        "-export([twice/1]).~n"
        "twice(X) -> 2 * abs(X).~n", [libname(libc)]),
    Forms = scan_forms(lists:flatten(Src)),
    {ok, Mod, Bin} = compile:forms(Forms, [return_errors]),
    {module, Mod} = code:load_binary(Mod, "cffi_pt_example.erl", Bin),
    cffi:defcstruct(div_t, [{quot, int}, {'rem', int}]),
    6 = Mod:twice(-3),
    3 = Mod:c_strlen(<<"abc">>),
    #{quot := 2, 'rem' := 1} = cffi:struct_to_map(Mod:c_div(7, 3), div_t),
    null = Mod:getenv(<<"CFFI_SURELY_UNSET">>),
    %% A failing call raises at the generated function's line
    try Mod:c_strlen(<<"a", 0>>), ct:fail(no_error)
    catch error:{bad_type, _}:St ->
        [{Mod, c_strlen, 1, Info} | _] = St,
        5 = proplists:get_value(line, Info)
    end.

scan_forms(Src) ->
    {ok, Tokens, _} = erl_scan:string(Src),
    split_forms(Tokens, []).

split_forms([], []) -> [];
split_forms([{dot, _} = Dot | Rest], Acc) ->
    {ok, Form} = erl_parse:parse_form(lists:reverse([Dot | Acc])),
    [Form | split_forms(Rest, [])];
split_forms([T | Rest], Acc) -> split_forms(Rest, [T | Acc]).

%% -------------------------------------------------------------------------
%% Helpers
%% -------------------------------------------------------------------------

trim_nul(Bin) -> binary:part(Bin, 0, byte_size(Bin) - 1).

libname(libm) -> case os:type() of {unix, darwin} -> "libm.dylib"; _ -> "libm.so.6" end;
libname(libc) -> case os:type() of {unix, darwin} -> "libc.dylib"; _ -> "libc.so.6" end.
