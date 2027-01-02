%% cffi_port_SUITE.erl — Common Test suite for cffi_port (port safe mode).

-module(cffi_port_SUITE).
-compile([export_all, nowarn_export_all]).

-include_lib("common_test/include/ct.hrl").

all() ->
    [t_load, t_sqrt, t_alloc_rw, t_struct_rw, t_array, t_crash_isolation,
     t_string_rw, t_read_pointer, t_library_stdout, t_bad_arg,
     t_concurrent, t_owner_exit, t_struct_by_value, t_nested_and_arrays,
     t_bind, t_errors, t_foreign_pointer].

init_per_suite(Config) ->
    Config.

end_per_suite(_Config) -> ok.

%% -------------------------------------------------------------------------
%% t_load: open libm, verify we get a port_lib back, then close.
%% -------------------------------------------------------------------------
t_load(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    {port_lib, Pid, _Handle} = Lib,
    true = is_pid(Pid),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_sqrt: call sqrt(4.0) → 2.0
%% -------------------------------------------------------------------------
t_sqrt(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    {ok, 2.0} = cffi_port:call(Lib, "sqrt", double, [{double, 4.0}]),
    {ok, R}   = cffi_port:call(Lib, "sqrt", double, [{double, 2.0}]),
    true      = abs(R - 1.41421356) < 1.0e-6,
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_alloc_rw: alloc, write int32, read it back, free.
%%
%% Note: alloc/2 returns {port_ptr,...} directly (no {ok,...} wrapper).
%%       read/2, write/3, free/1 operate on port_ptr.
%% -------------------------------------------------------------------------
t_alloc_rw(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    Ptr = cffi_port:alloc(Lib, 4),
    ok  = cffi_port:write(Ptr, int32, 42),
    42  = cffi_port:read(Ptr, int32),
    ok  = cffi_port:free(Ptr),
    ok  = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_struct_rw: write two int32 fields, read back with ptr_add.
%% -------------------------------------------------------------------------
t_struct_rw(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    Ptr = cffi_port:alloc(Lib, 8),
    ok  = cffi_port:write(Ptr, int32, 10),
    P1  = cffi_port:ptr_add(Ptr, 4),
    ok  = cffi_port:write(P1, int32, 20),
    10  = cffi_port:read(Ptr, int32),
    20  = cffi_port:read(P1, int32),
    ok  = cffi_port:free(Ptr),
    ok  = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_array: write a double array, call cbrt on each element.
%% -------------------------------------------------------------------------
t_array(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    Vals = [1.0, 8.0, 27.0],
    Ptr  = cffi_port:alloc(Lib, 8 * length(Vals)),
    lists:foldl(fun(V, P) ->
        ok = cffi_port:write(P, double, V),
        cffi_port:ptr_add(P, 8)
    end, Ptr, Vals),
    %% Read back, call cbrt, check result equals 1.0, 2.0, 3.0
    lists:foldl(fun(Expected, P) ->
        V    = cffi_port:read(P, double),
        {ok, Cb} = cffi_port:call(Lib, "cbrt", double, [{double, V}]),
        true = abs(Cb - Expected) < 1.0e-10,
        cffi_port:ptr_add(P, 8)
    end, Ptr, [1.0, 2.0, 3.0]),
    ok = cffi_port:free(Ptr),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_crash_isolation: kill the port OS process — VM must survive.
%% -------------------------------------------------------------------------
t_crash_isolation(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    {port_lib, Pid, _} = Lib,
    Port = cffi_port:lib_port(Lib),
    {os_pid, OsPid} = erlang:port_info(Port, os_pid),
    os:cmd("kill -9 " ++ integer_to_list(OsPid)),
    timer:sleep(200),
    %% Next call should return an error — not crash the VM
    Res = cffi_port:call(Lib, "sqrt", double, [{double, 4.0}]),
    true = case Res of
               {error, _} -> true;
               _           -> false
           end,
    %% Server process should be dead by now
    false = is_process_alive(Pid),
    ct:comment("VM survived port crash: ~p", [Res]).

%% -------------------------------------------------------------------------
%% t_string_rw: strings of every short length read back as strings. The
%% response is decoded by request kind, not by its length (a 3-byte string
%% once came back as an integer).
%% -------------------------------------------------------------------------
t_string_rw(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    Ptr = cffi_port:alloc(Lib, 16),
    lists:foreach(fun(N) ->
        S = binary:copy(<<"x">>, N),
        ok = cffi_port:write(Ptr, string, S),
        S = cffi_port:read(Ptr, string)
    end, lists:seq(0, 10)),
    ok = cffi_port:free(Ptr),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_read_pointer: a pointer read from memory is a port_ptr, usable again.
%% -------------------------------------------------------------------------
t_read_pointer(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    Box = cffi_port:alloc(Lib, 8),
    Val = cffi_port:alloc(Lib, 4),
    ok  = cffi_port:write(Val, int32, 99),
    ok  = cffi_port:write(Box, pointer, Val),
    Val = cffi_port:read(Box, pointer),
    99  = cffi_port:read(cffi_port:read(Box, pointer), int32),
    ok  = cffi_port:write(Box, pointer, null),
    null = cffi_port:read(Box, pointer),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_library_stdout: a library writing to stdout doesn't break the protocol.
%% -------------------------------------------------------------------------
t_library_stdout(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libc)),
    {ok, 0} = cffi_port:call(Lib, "write", int64,
                  [{int32, 1}, {string, <<>>}, {uint64, 0}]),
    {ok, 1} = cffi_port:call(Lib, "write", int64,
                  [{int32, 1}, {string, <<"\n">>}, {uint64, 1}]),
    {ok, 3} = cffi_port:call(Lib, "abs", int32, [{int32, -3}]),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_bad_arg: a bad argument raises in the caller; the library lives on.
%% -------------------------------------------------------------------------
t_bad_arg(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libc)),
    Ptr = cffi_port:alloc(Lib, 4),
    true = raises(fun() -> cffi_port:call(Lib, "abs", int32, [{int32, foo}]) end),
    true = raises(fun() -> cffi_port:write(Ptr, int32, 1.5) end),
    true = is_process_alive(cffi_port:lib_pid(Lib)),
    {ok, 3} = cffi_port:call(Lib, "abs", int32, [{int32, -3}]),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_concurrent: requests from many processes are all answered, in turn.
%% -------------------------------------------------------------------------
t_concurrent(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libc)),
    Self = self(),
    Pids = [spawn(fun() ->
                Self ! {self(), [cffi_port:call(Lib, "abs", int32, [{int32, -I * J}])
                                 || J <- lists:seq(1, 20)]}
            end) || I <- lists:seq(1, 20)],
    lists:foreach(fun({I, Pid}) ->
        Expected = [{ok, I * J} || J <- lists:seq(1, 20)],
        receive {Pid, Expected} -> ok after 10000 -> ct:fail(timeout) end
    end, lists:zip(lists:seq(1, 20), Pids)),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_owner_exit: the library's server and OS process go when its owner does.
%% -------------------------------------------------------------------------
t_owner_exit(_Config) ->
    Self = self(),
    Owner = spawn(fun() ->
        {ok, Lib} = cffi_port:load(libname(libm)),
        Self ! {lib, cffi_port:lib_pid(Lib)},
        receive stop -> ok end
    end),
    Pid = receive {lib, P} -> P after 5000 -> ct:fail(no_lib) end,
    Ref = erlang:monitor(process, Pid),
    Owner ! stop,
    receive {'DOWN', Ref, process, Pid, _} -> ok
    after 5000 -> ct:fail(server_outlived_owner)
    end.

%% -------------------------------------------------------------------------
%% t_struct_by_value: div_t div(int, int); char *inet_ntoa(struct in_addr)
%% -------------------------------------------------------------------------
t_struct_by_value(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libc)),
    cffi_type:defcstruct(div_t, [{quot, int}, {'rem', int}]),
    {ok, D} = cffi_port:call(Lib, "div", div_t, [{int, 17}, {int, 5}]),
    #{quot := 3, 'rem' := 2} = cffi_port:struct_to_map(D, div_t),
    ok = cffi_port:free(D),
    cffi_type:defcstruct(in_addr, [{s_addr, uint32}]),
    <<Addr:32/native>> = <<127, 0, 0, 1>>,
    {ok, <<"127.0.0.1">>} = cffi_port:call(Lib, "inet_ntoa", string,
                                           [{in_addr, #{s_addr => Addr}}]),
    {ok, <<"10.0.0.2">>} = cffi_port:call(Lib, "inet_ntoa", string,
                                          [{in_addr, <<10, 0, 0, 2>>}]),
    P = cffi_port:alloc_struct(Lib, in_addr),
    ok = cffi_port:write(P, in_addr, #{s_addr => Addr}),
    {ok, <<"127.0.0.1">>} = cffi_port:call(Lib, "inet_ntoa", string, [{in_addr, P}]),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_nested_and_arrays: struct_to_map/map_to_struct with nesting and arrays
%% -------------------------------------------------------------------------
t_nested_and_arrays(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    cffi_type:defcstruct(pt, [{x, double}, {y, double}]),
    cffi_type:defcstruct(poly, [{n, int32}, {pts, {array, pt, 2}}, {tags, {array, uint8, 3}}]),
    P = cffi_port:alloc_struct(Lib, poly),
    M = #{n => 2, pts => [#{x => 1.0, y => 2.0}, #{x => 3.0, y => 4.0}], tags => [7, 8, 9]},
    ok = cffi_port:map_to_struct(P, poly, M),
    M = cffi_port:struct_to_map(P, poly),
    Pts = cffi_port:struct_read(P, poly, pts),
    #{x := 3.0} = cffi_port:struct_to_map(cffi_port:array_ptr(Pts, pt, 1), pt),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_bind: bind/call_fn in port mode
%% -------------------------------------------------------------------------
t_bind(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libm)),
    {ok, Sqrt} = cffi_port:bind(Lib, "sqrt", double, [double]),
    {ok, 3.0} = cffi_port:call_fn(Sqrt, [9.0]),
    {error, {bad_arity, 1, 0}} = cffi_port:call_fn(Sqrt, []),
    ok = cffi_port:close(Lib),
    {ok, Libc} = cffi_port:load(libname(libc)),
    Buf = cffi_port:alloc(Libc, 32),
    {ok, Snp} = cffi_port:bind(Libc, "snprintf", int, [pointer, size_t, string, int, float],
                               [{variadic, 3}]),
    {ok, 6} = cffi_port:call_fn(Snp, [Buf, 32, "%d %.1f", 42, 2.5]),
    <<"42 2.5">> = cffi_port:read(Buf, string),
    ok = cffi_port:close(Libc).

%% -------------------------------------------------------------------------
%% t_errors: memory errors raise {cffi, _}; strings with NUL are refused
%% -------------------------------------------------------------------------
t_errors(_Config) ->
    {ok, Lib} = cffi_port:load(libname(libc)),
    null = cerr(fun() -> cffi_port:read(cffi_port:null(Lib), int32) end),
    null = cerr(fun() -> cffi_port:free(cffi_port:null(Lib)) end),
    true = cffi_port:is_null(null),
    {ok, null} = cffi_port:call(Lib, "getenv", pointer, [{string, <<"CFFI_SURELY_UNSET">>}]),
    {bad_value, string, _} = cerr(fun() ->
        cffi_port:call(Lib, "strlen", size_t, [{string, <<"a", 0, "b">>}])
    end),
    {ok, 3} = cffi_port:call(Lib, "strlen", size_t, [{string, <<"abc">>}]),
    ok = cffi_port:close(Lib).

%% -------------------------------------------------------------------------
%% t_foreign_pointer: a pointer of one library's process can't be passed
%% to another's
%% -------------------------------------------------------------------------
t_foreign_pointer(_Config) ->
    {ok, A} = cffi_port:load(libname(libc)),
    {ok, B} = cffi_port:load(libname(libc)),
    P = cffi_port:alloc(A, 8),
    ok = cffi_port:write(P, string, <<"hi">>),
    {ok, 2} = cffi_port:call(A, "strlen", size_t, [{pointer, P}]),
    {foreign_pointer, P} = cerr(fun() ->
        cffi_port:call(B, "strlen", size_t, [{pointer, P}])
    end),
    ok = cffi_port:close(A),
    ok = cffi_port:close(B).

cerr(F) ->
    try F() of R -> {returned, R} catch error:{cffi, Reason} -> Reason end.

raises(F) ->
    try F() of _ -> false catch error:_ -> true end.

libname(libc) -> case os:type() of {unix, darwin} -> "libc.dylib"; _ -> "libc.so.6" end;
libname(libm) -> case os:type() of {unix, darwin} -> "libm.dylib"; _ -> "libm.so.6" end.
