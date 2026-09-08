-module(mn_climber_modernization_tests).

-include_lib("eunit/include/eunit.hrl").

pid_change_node_supports_otp_27_pid_format_test() ->
    Pid = self(),
    NewNode = 'renamed@127.0.0.1',
    ChangedPid = mn_climber_misc:pid_change_node(Pid, NewNode),
    ?assertEqual(NewNode, node(ChangedPid)).

lock_file_is_exclusive_test() ->
    Path = temp_path("lock"),
    try
        ?assertEqual(ok, mn_climber_file:lock_file(Path)),
        ?assertEqual({error, eexist}, mn_climber_file:lock_file(Path))
    after
        file:delete(Path)
    end.

term_file_roundtrip_test() ->
    Path = temp_path("terms"),
    Terms = [{version, 3}, [step_a, step_b]],
    try
        ?assertEqual(ok, mn_climber_file:write_term_file(Path, Terms)),
        ?assertEqual({ok, Terms}, mn_climber_file:read_term_file(Path))
    after
        file:delete(Path),
        file:delete(Path ++ ".tmp")
    end.

recursive_copy_and_delete_use_standard_file_api_test() ->
    Root = temp_path("tree"),
    Source = filename:join(Root, "source"),
    Destination = filename:join(Root, "destination"),
    SourceFile = filename:join(Source, "nested/value.txt"),
    DestinationFile = filename:join(Destination, "nested/value.txt"),
    try
        ok = filelib:ensure_dir(SourceFile),
        ok = file:write_file(SourceFile, <<"value">>),
        ?assertEqual(ok, mn_climber_file:recursive_copy(Source, Destination)),
        ?assertEqual({ok, <<"value">>}, file:read_file(DestinationFile))
    after
        mn_climber_file:recursive_delete([Root])
    end.

temp_path(Suffix) ->
    Name = io_lib:format(
        "mn_climber_~B_~s",
        [erlang:unique_integer([positive, monotonic]), Suffix]
    ),
    filename:join(os:getenv("TMPDIR", "/tmp"), lists:flatten(Name)).
