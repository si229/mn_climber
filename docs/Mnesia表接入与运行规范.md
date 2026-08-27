# Mnesia 表接入与运行规范

本文面向把 `mn_climber` 作为构建与启动依赖的 Erlang/OTP 应用，固定表定义、
启动、读写、事务、升级和恢复边界。`mn_climber` 只负责发现表定义、初始化
Mnesia、校验表结构和编排 schema upgrade；它不是业务 repository，不解释业务
Schema，也不提供通用 CRUD。

## 1. 所有权与总体边界

每张表必须属于一个明确的 OTP Application：

- 拥有者 App 定义 record、业务不变量、索引、写入命令和升级步骤。
- 基础设施 store 封装 Mnesia 启动等待、读写和事务错误归一化。
- repository 把业务命令映射为带锁的读写，不把原始 Mnesia 行透传到网络层。
- Application callback 在启动 supervisor 前完成本 App 所有表的等待与严格校验。

禁止为了“方便共享”把不同业务 App 的 record 堆入一个通用 Storage 表入口。
跨 App 只调用对方 facade，不直接调用对方 repository。

## 2. `use_mn_climber` 是按 App 开关

在真正拥有表定义的 Application 环境中显式开启：

```erlang
{application, my_app, [
    {applications, [kernel, stdlib, lager, mn_climber, mnesia]},
    {env, [
        {use_mn_climber, true}
    ]},
    {mod, {my_app_app, []}}
]}.
```

也可由 `sys.config` 按环境覆盖：

```erlang
[
    {my_app, [{use_mn_climber, true}]},
    {mn_climber, [{auto_init, true}, {auto_upgrade, true}]}
].
```

`mn_climber` 启动时只扫描同时满足以下条件的模块：

1. 模块所属 Application 已 loaded；
2. 该 Application 的 `use_mn_climber` 为 `true`；
3. 模块在 Application 的 `modules` 列表中；
4. 模块声明 `-behaviour(mn_climber_table)`。

未配置或配置为 `false` 的 App 不参与表定义和
`mn_climber_upgrade` attribute 扫描。发现只在 `mn_climber` 启动时执行一次；
运行期修改开关不会热更新定义。

公共依赖库若只是被动返回通用表定义、没有独立 OTP Application 生命周期，不应开启自身的
`use_mn_climber`，应由消费方的表拥有者 App 提供表定义入口。若公共依赖本身就是独立 OTP
Application，并明确拥有该表、监督树和启动验证，则由公共依赖 App 自己开启
`use_mn_climber` 并声明表定义；消费 App 只能声明依赖和运行配置，不得重复聚合同一张表。

## 3. 表定义必须有集中入口

每个已开启 App 推荐只设一个 `mn_climber_table` behaviour 入口。各业务 repository
可暴露自己的 `table_definitions/0`，但只由这个入口汇总，避免表定义重复或散落。

```erlang
-module(my_app_mnesia_schema).
-behaviour(mn_climber_table).

-export([table_definitions/0]).

table_definitions() ->
    my_app_account_repository:table_definitions()
    ++ my_app_order_repository:table_definitions().
```

如果 App 只有少量表，定义可直接留在该入口模块中。不要为了形式再增加只转发参数的层。

### 3.1 record、attributes 和 match

```erlang
-record(my_account, {
    id,
    status = active,
    document_version = 0
}).

table_definitions() ->
    [{my_account, [
        {type, ordered_set},
        {disc_copies, [node()]},
        {record_name, my_account},
        {attributes, record_info(fields, my_account)},
        {match, #my_account{_ = '_'}}
    ]}].
```

- record 是行结构的权威定义；多个模块共用时放在拥有者 App 的 `include/`。
- `record_name` 必须与实际行 tuple 的第一个元素一致。
- `attributes` 必须使用 `record_info(fields, RecordName)`，不要手写第二份字段列表。
- `match` 是 `mn_climber` 的内容完整性配置，不会传给 `mnesia:create_table/2`。
  它必须覆盖整个 record；存在嵌套 record 时也要显式写出嵌套形状。
- 当前内容校验只抽取表的第一个 key 及其行执行 match spec；空表直接通过。
  因此 `match` 是启动不变量检查，不是全表业务数据校验器。

表的 `type`、copy 类型和 `index` 也属于拥有者定义。索引位置使用 record 字段位置：

```erlang
{index, [#my_account.status]}
```

`mn_climber` 当前内置 schema integrity 主要校验 `attributes` 和 `match`。生产不变量
还包括 `record_name`、`type`、copy 类型和索引时，拥有者 App 必须在启动检查中通过
`mnesia:table_info/2` 继续严格比对。

## 4. 只能在 Application 启动路径建表

`mn_climber` 的 `auto_init = true` 会在其 Application 启动时：

1. 发现已启用 App 的表定义；
2. 初始化或启动 Mnesia schema；
3. 创建缺失表；
4. 等待表就绪并检查 `attributes` 与 `match`。

消费 App 的 Application callback 必须在启动 supervisor 前再等待本 App 拥有的表，
并校验本 App 要求的全部 schema 不变量。任一步失败就返回启动错误，不带空表或
降级存储继续对外服务。

```erlang
-module(my_app_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) ->
    case my_app_mnesia_store:init() of
        ok -> my_app_sup:start_link();
        {error, Reason} -> {error, {mnesia_init_failed, Reason}}
    end.

stop(_State) -> ok.
```

严禁在以下位置调用 `mnesia:create_table/2`、`mn_climber_mnesia:init/0`
或任何 `ensure_table` 式补建逻辑：

- HTTP/WebSocket/MQ handler；
- 业务 command、query 或 repository 日常读写入口；
- 超时、`badarg`、`no_exists` 或事务失败的 catch 分支；
- 定时器、清理 worker 或健康检查。

Application 启动成功后，表存在就是运行不变量。运行期缺表必须显式暴露并修复
启动顺序、表所有权或部署，不得临时补建。

## 5. 读写和事务边界

### 5.1 基础设施 store

store 只封装 Mnesia 运行错误与统一返回值，不解释 account、order、balance 等业务
Schema。例如：

```erlang
transaction(Fun) when is_function(Fun, 0) ->
    case catch mnesia:transaction(Fun) of
        {atomic, Result} -> {ok, Result};
        {aborted, {no_exists, _}} -> {error, mnesia_unavailable};
        {aborted, {node_not_running, _}} -> {error, mnesia_unavailable};
        {aborted, Reason} -> {error, Reason};
        {'EXIT', Reason} -> {error, {mnesia_transaction_failed, Reason}}
    end.
```

不要在 store 中新增“万能 CRUD”、字段默认值、业务表名分支或数据修复。

### 5.2 repository

- 只读查询可使用 `dirty_read`、`dirty_index_read` 或明确的只读事务，前提是业务
  允许非事务快照。
- 单行版本比对、唯一索引、幂等键、跨表不变量和“检查后写入”必须在同一
  `mnesia:transaction/1` 中完成，并对权威 key 使用 `write` 锁。
- 并发上限或集合不变量要在同一事务中按业务 key 串行化；没有合适 key 时才
  使用表写锁。
- `mnesia:abort(Reason)` 会回滚本事务所有写入。若一个“拒绝”结果必须提交尝试
  计数、锁定时间或一次性消费，应在事务内正常返回 `{rejected, Reason}`，事务外
  再映射为 `{error, Reason}`。
- 一次性 token/grant 的校验、消费与权威状态写入必须在同一事务中。
- 事务内不调用网络、外部服务或无界阻塞代码。

内部强类型 record 由生产端保证结构，不要在每层重复遍历字段。数据库中的旧行和
外部输入仍属于外部数据，应在 repository 映射边界及升级路径校验。

### 5.3 只读与命令分离

`get`、`find`、`list`、`query`、`check`、`validate`、`health` 类接口必须只读，
不得创建、删除、升级、清理、修复或回填数据。修改状态必须通过名称明确的
`create`、`update`、`consume`、`cleanup`、`upgrade` 或 `repair` 命令。

### 5.4 禁止 fallback

生产配置为 `disc_copies` 时，创建失败必须让启动失败。禁止：

- 从 `disc_copies` 静默降级为 `ram_copies`；
- 从 Mnesia 降级到 ETS、进程 map、MongoDB 或本地文件；
- 在数据库不可用时用时间戳、随机数或进程计数代替持久 ID；
- 捕获内部不变量错误并返回空结果或伪成功。

## 6. copy、目录、节点与恢复

### 6.1 copy 类型

- `disc_copies`：生产持久业务数据的默认选择。
- `disc_only_copies`：只在确有大表内存压力且已验证访问性能时使用。
- `ram_copies`：只用于可丢失临时数据或测试。不得以“开发方便”替代生产持久表。

每张表必须显式声明 copy 类型和节点列表。单节点应用通常使用
`{disc_copies, [node()]}`。`mn_climber` 源自去除集群逻辑的 RabbitMQ Mnesia 模块，
不应把它当作多节点 schema 协调器。

### 6.2 Mnesia 目录和节点名

- 在 `mn_climber`/Mnesia 启动前配置最终 `mnesia.dir`。
- 生产目录必须位于持久磁盘，运行用户可读写，且每个 BEAM 节点独占一份。
- Mnesia schema 绑定 Erlang 节点名。备份恢复默认必须使用原节点名、原目录和兼容代码版本。
- 不得让两个运行中的 BEAM 进程共享同一 Mnesia 目录。
- 节点改名流程尚未作为已完成能力对外承诺；不得在生产恢复中临时调用
  `mn_climber_mnesia_rename` 猜测转换。

### 6.3 备份与恢复流程

1. 停止业务入口并优雅停止拥有者 Application。
2. 确认 Mnesia 已停止；目录级复制不得与写入并发。
3. 完整备份 Mnesia 目录，同时记录节点名、代码版本和 schema version。
4. 恢复时先保留当前目录的不可变副本，再用备份替换目标目录。
5. 使用原节点名启动，等待 Application schema 校验成功后再恢复流量。
6. 若出现 attributes、match、copy 或索引不符，停止并使用明确升级/修复流程；
   不得清空数据、重建空表或切换 fallback 来获得 ready。

`mn_climber_mnesia:reset/0` 会删除 schema 并清空 Mnesia 目录，属于破坏性运维命令。
只能在明确目标目录、已备份且有书面操作授权时使用，不得进入应用自启动或
健康恢复路径。

## 7. Schema 升级

字段、record 形状或索引变化必须使用显式升级，不依赖启动时的默认值、
双读、双写或旧格式 fallback。

```erlang
-module(my_app_mnesia_upgrade).

-include("my_app_storage.hrl").

-export([add_account_status/0]).

-mn_climber_upgrade({add_account_status, []}).

add_account_status() ->
    {atomic, ok} = mnesia:transform_table(
        my_account,
        fun({my_account, Id, Version}) ->
            {my_account, Id, active, Version}
        end,
        record_info(fields, my_account)),
    ok.
```

有依赖的升级通过第二个元素声明：

```erlang
-mn_climber_upgrade({add_account_index, [add_account_status]}).
```

要求：

- upgrade name 在所有已启用 App 中全局唯一；
- 函数必须导出、参数为 0，成功返回 `ok`；
- `Requires` 只引用已存在的 upgrade name，不能形成环；
- 升级函数必须确定、可审计，不访问网络或外部服务；
- 首次空 schema 启动会直接创建当前表并记录 desired version，不逐步重放历史 upgrade；
- 部署前必须用生产数据形状的脱敏副本验证升级。

开启 `auto_upgrade` 时，`mn_climber` 会在升级前备份 Mnesia 目录，并写入
`schema_upgrade_lock`。全部步骤成功后记录 `schema_version` 并删除 lock；
随后完成 Mnesia 启动和 schema integrity/`auto_init` 检查时，会在 supervisor
启动前删除临时 upgrade backup。若升级失败，lock 会保留并阻止自动重试。
此时必须保留现场、检查 backup/lock/日志并执行明确恢复，不得只删 lock 后反复启动。

## 8. 测试规范

每个接入 App 至少覆盖：

1. `use_mn_climber = true` 发现本 App 入口，`false`/缺失时不发现；
2. 全新空目录可创建全部表，表的 record、attributes、type、copy 和索引正确；
3. 已存在表可重启，数据不丢失；
4. attributes 不一致时启动失败；
5. 首行不符合 `match` 时启动失败；
6. 拥有者要求的 record_name、type、copy 或索引不一致时，App 自身启动校验失败；
7. 事务成功时多表全部提交，`mnesia:abort` 时全部回滚；
8. 并发创建、唯一索引、版本比对和幂等键只产生一个权威结果；
9. 需提交计数的拒绝路径在返回错误后仍保留已提交计数；
10. upgrade 依赖顺序、数据转换、版本记录和失败 lock 行为正确；
11. 停止并重启 Mnesia/节点后 `disc_copies` 仍可读；
12. 读取、校验和健康接口没有写入副作用。

测试必须使用唯一临时 Mnesia 目录，并在用例前创建 schema、启动 Mnesia，
用例后停止 Mnesia 并删除临时目录。不得复用开发节点的正式目录，也不得依赖
测试顺序。需验证节点名时使用独立测试节点。

## 9. 最小接入模板

以下结构足以接入，不需要新建通用 DAO 或额外 OTP App：

```text
my_app/
├─ include/
│  └─ my_app_storage.hrl
├─ src/
│  ├─ my_app.app.src
│  ├─ application/
│  │  ├─ my_app_app.erl
│  │  └─ my_app_sup.erl
│  ├─ mnesia/
│  │  ├─ my_app_mnesia_schema.erl
│  │  └─ my_app_mnesia_store.erl
│  └─ repository/
│     └─ my_app_account_repository.erl
└─ test/
   ├─ my_app_mnesia_schema_tests.erl
   └─ my_app_account_repository_tests.erl
```

record：

```erlang
%% include/my_app_storage.hrl
-record(my_account, {
    id,
    status = active,
    document_version = 0
}).
```

表入口：

```erlang
%% src/mnesia/my_app_mnesia_schema.erl
-module(my_app_mnesia_schema).
-behaviour(mn_climber_table).

-include("my_app_storage.hrl").

-export([table_definitions/0]).

table_definitions() ->
    [{my_account, [
        {type, ordered_set},
        {disc_copies, [node()]},
        {record_name, my_account},
        {attributes, record_info(fields, my_account)},
        {match, #my_account{_ = '_'}}
    ]}].
```

store 启动检查：

```erlang
%% src/mnesia/my_app_mnesia_store.erl
-module(my_app_mnesia_store).

-include("my_app_storage.hrl").

-export([init/0, transaction/1, dirty_read/2]).

init() ->
    case mnesia:wait_for_tables([my_account], 30000) of
        ok -> verify_schema();
        {timeout, Tables} -> {error, {table_wait_timeout, Tables}};
        {error, Reason} -> {error, {table_wait_failed, Reason}}
    end.

verify_schema() ->
    ExpectedAttributes = record_info(fields, my_account),
    case {mnesia:table_info(my_account, attributes),
            mnesia:table_info(my_account, record_name),
            mnesia:table_info(my_account, type),
            mnesia:table_info(my_account, storage_type)} of
        {ExpectedAttributes, my_account, ordered_set, disc_copies} -> ok;
        Actual -> {error, {table_schema_mismatch, my_account, Actual}}
    end.

transaction(Fun) when is_function(Fun, 0) ->
    case mnesia:transaction(Fun) of
        {atomic, Result} -> {ok, Result};
        {aborted, Reason} -> {error, Reason}
    end.

dirty_read(Table, Key) ->
    try {ok, mnesia:dirty_read(Table, Key)}
    catch exit:Reason -> {error, {dirty_read_failed, Table, Key, Reason}}
    end.
```

repository 写入：

```erlang
%% src/repository/my_app_account_repository.erl
-module(my_app_account_repository).

-include("my_app_storage.hrl").

-export([get/1, update_status/3]).

get(Id) ->
    case my_app_mnesia_store:dirty_read(my_account, Id) of
        {ok, [#my_account{} = Account]} -> {ok, Account};
        {ok, []} -> not_found;
        {error, _Reason} = Error -> Error
    end.

update_status(Id, ExpectedVersion, Status) ->
    transaction_result(my_app_mnesia_store:transaction(fun() ->
        case mnesia:read(my_account, Id, write) of
            [] -> not_found;
            [Account = #my_account{document_version = ExpectedVersion}] ->
                Updated = Account#my_account{status = Status,
                    document_version = ExpectedVersion + 1},
                mnesia:write(Updated),
                {updated, Updated};
            [_] -> mnesia:abort(version_conflict)
        end
    end)).

transaction_result({ok, {updated, Account}}) -> {ok, Account};
transaction_result({ok, not_found}) -> not_found;
transaction_result({error, Reason}) -> {error, Reason}.
```

Application 必须在 `my_app_mnesia_store:init/0` 成功后才启动 supervisor。
`rebar3` 生成的 Application `modules` 列表必须包含 `my_app_mnesia_schema`，否则
`mn_climber` 不会发现它。

## 10. 上线前检查清单

- [ ] 只有表拥有者 App 开启 `use_mn_climber`；独立公共 OTP App 拥有表时也遵守同一规则。
- [ ] 每个 App 只有一个可发现的集中表定义入口。
- [ ] 所有表都有 record、record_name、attributes、match、type 和明确 copy。
- [ ] 持久表使用 `disc_copies`，且失败时不降级。
- [ ] Application 在 supervisor 之前等待并严格校验所有表。
- [ ] 业务点没有建表、补表、清表或 fallback。
- [ ] 唯一性、幂等性、版本和跨表写在同一事务内。
- [ ] 只读接口无隐式写入。
- [ ] Mnesia 目录持久、独占、可写，节点名与恢复方案固定。
- [ ] schema 变化有显式 upgrade、脱敏副本验证和失败恢复演练。
- [ ] 定义、事务、并发、重启和 upgrade 测试全部通过。
