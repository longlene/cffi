%% cffi_port_SUITE.erl — Common Test suite for cffi_port (port safe mode).

-module(cffi_port_SUITE).
-compile([export_all, nowarn_export_all]).

-include_lib("common_test/include/ct.hrl").

all() ->
    [t_load, t_sqrt, t_alloc_rw, t_struct_rw, t_array, t_crash_isolation,
     t_string_rw, t_read_pointer, t_library_stdout, t_bad_arg,
     t_concurrent, t_owner_exit].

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

raises(F) ->
    try F() of _ -> false catch error:_ -> true end.

libname(libc) -> case os:type() of {unix, darwin} -> "libc.dylib"; _ -> "libc.so.6" end;
libname(libm) -> case os:type() of {unix, darwin} -> "libm.dylib"; _ -> "libm.so.6" end.
