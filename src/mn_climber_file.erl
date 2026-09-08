%% The contents of this file are subject to the Mozilla Public License
%% Version 1.1 (the "License"); you may not use this file except in
%% compliance with the License. You may obtain a copy of the License
%% at http://www.mozilla.org/MPL/
%%
%% Software distributed under the License is distributed on an "AS IS"
%% basis, WITHOUT WARRANTY OF ANY KIND, either express or implied. See
%% the License for the specific language governing rights and
%% limitations under the License.
%%
%% The Original Code is RabbitMQ.
%%
%% The Initial Developer of the Original Code is GoPivotal, Inc.
%% Copyright (c) 2011-2015 Pivotal Software, Inc.  All rights reserved.
%%

-module(mn_climber_file).

-include_lib("kernel/include/file.hrl").

-export([is_dir/1, ensure_dir/1]).
-export([read_term_file/1, write_term_file/2]).
-export([recursive_delete/1, recursive_copy/2]).
-export([lock_file/1]).

-define(TMP_EXT, ".tmp").

%%----------------------------------------------------------------------------

-type ok_or_error() :: ok | {error, term()}.

-spec is_dir((file:filename())) -> boolean().
-spec ensure_dir((file:filename())) -> ok_or_error().
-spec read_term_file
    (file:filename()) -> {ok, [term()]} | {error, term()}.
-spec write_term_file(file:filename(), [any()]) -> ok_or_error().
-spec recursive_delete([file:filename()]) ->
    ok | {error, term()}.
-spec recursive_copy(file:filename(), file:filename()) ->
    ok | {error, term()}.
-spec lock_file(file:filename()) -> ok | {error, term()}.

%%----------------------------------------------------------------------------

is_dir(Dir) -> is_dir_internal(file:read_file_info(Dir)).

is_dir_no_handle(Dir) -> is_dir_internal(file:read_file_info(Dir)).

is_dir_internal({ok, #file_info{type = directory}}) -> true;
is_dir_internal(_) -> false.

ensure_dir(File) -> filelib:ensure_dir(File).

read_term_file(File) ->
    file:consult(File).

write_term_file(File, Terms) ->
    write_file(File, iolist_to_binary([io_lib:format("~tp.~n", [Term]) || Term <- Terms])).

write_file(Path, Data) -> write_file(Path, Data, []).

write_file(Path, Data, Modes) ->
    Modes1 = [binary, write | (Modes -- [binary, write])],
    case make_binary(Data) of
        Bin when is_binary(Bin) ->
            write_file1(Path, Bin, Modes1);
        {error, _} = E -> E
    end.

%% make_binary/1 is based on the corresponding function in the
%% kernel/file.erl module of the Erlang R14B02 release, which is
%% licensed under the EPL.

make_binary(Bin) when is_binary(Bin) ->
    Bin;
make_binary(List) ->
    try
        iolist_to_binary(List)
    catch error:Reason ->
        {error, Reason}
    end.

write_file1(Path, Bin, Modes) ->
    try
        with_synced_copy(Path, Modes,
            fun(Hdl) ->
                ok = file:write(Hdl, Bin)
            end)
    catch
        error:{badmatch, Error} -> Error;
        _:{error, Error} -> {error, Error}
    end.

with_synced_copy(Path, Modes, Fun) ->
    case lists:member(append, Modes) of
        true ->
            {error, append_not_supported, Path};
        false ->
            Bak = Path ++ ?TMP_EXT,
            case file:open(Bak, Modes) of
                {ok, Hdl} ->
                    try
                        Result = Fun(Hdl),
                        ok = file:sync(Hdl),
                        ok = file:rename(Bak, Path),
                        Result
                    after
                        file:close(Hdl)
                    end;
                {error, _} = E -> E
            end
    end.

recursive_delete(Files) ->
    lists:foldl(
        fun(Path, ok) -> recursive_delete1(Path);
            (_Path, {error, _Err} = Error) -> Error
        end, ok, Files).

recursive_delete1(Path) ->
    case is_dir_no_handle(Path) and not(is_symlink_no_handle(Path)) of
        false ->
            case file:delete(Path) of
                ok -> ok;
                {error, enoent} -> ok; %% Path doesn't exist anyway
                {error, Err} -> {error, {Path, Err}}
            end;
        true ->
            case file:list_dir(Path) of
                {ok, FileNames} ->
                    case lists:foldl(
                        fun(FileName, ok) ->
                            recursive_delete1(
                                filename:join(Path, FileName));
                            (_FileName, Error) ->
                                Error
                        end, ok, FileNames) of
                        ok ->
                            case file:del_dir(Path) of
                                ok -> ok;
                                {error, Err} -> {error, {Path, Err}}
                            end;
                        {error, _Err} = Error ->
                            Error
                    end;
                {error, Err} ->
                    {error, {Path, Err}}
            end
    end.

is_symlink_no_handle(File) ->
    case file:read_link(File) of
        {ok, _} -> true;
        _ -> false
    end.

recursive_copy(Src, Dest) ->
    %% Note that this uses the 'file' module and, hence, shouldn't be
    %% run on many processes at once.
    case is_dir(Src) of
        false ->
            case file:copy(Src, Dest) of
                {ok, _Bytes} -> ok;
                {error, enoent} -> ok; %% Path doesn't exist anyway
                {error, Err} -> {error, {Src, Dest, Err}}
            end;
        true ->
            case file:list_dir(Src) of
                {ok, FileNames} ->
                    case file:make_dir(Dest) of
                        ok ->
                            lists:foldl(
                                fun(FileName, ok) ->
                                    recursive_copy(
                                        filename:join(Src, FileName),
                                        filename:join(Dest, FileName));
                                    (_FileName, Error) ->
                                        Error
                                end, ok, FileNames);
                        {error, Err} ->
                            {error, {Src, Dest, Err}}
                    end;
                {error, Err} ->
                    {error, {Src, Dest, Err}}
            end
    end.

lock_file(Path) ->
    case file:open(Path, [write, exclusive]) of
        {ok, Lock} -> file:close(Lock);
        {error, _} = Error -> Error
    end.
