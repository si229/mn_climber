mn_climber
=====
从 RabbitMQ Server 早期代码中分离出的 Mnesia 表结构管理库，当前版本面向 Erlang/OTP 27，
使用 OTP Logger 和标准文件 API，不再依赖 Lager 或 RabbitMQ 内部模块。

## 使用
将 `mn_climber` 加入应用依赖，并在**拥有 Mnesia 表的 OTP Application** 环境中显式配置：

```erlang
{my_storage_app, [
    {use_mn_climber, true}
]}
```

该配置既可以写在 `my_storage_app.app.src` 的 `env`，也可以由 `sys.config` 覆盖。
`mn_climber` 启动时只扫描同时满足以下条件的模块：

1. 模块属于一个已经 loaded 的 OTP Application；
2. 该 Application 的 `use_mn_climber` 为 `true`；
3. 模块声明了 `-behaviour(mn_climber_table)` 或 `-behavior(mn_climber_table)`；
4. 模块出现在该 Application 的 `modules` 列表中。

未配置或配置为 `false` 的 Application 不参与表定义与 upgrade attribute 扫描。扫描只在
`mn_climber` 启动时执行一次；启动后再修改 `use_mn_climber` 不会自动重新发现模块，必须按
正常 OTP 启动顺序重新启动相关 Application。

公共依赖库若只是被动提供表定义、没有自己的 OTP Application 生命周期，不应为了被发现而
全局开启 `use_mn_climber`；应由消费工程的表拥有者 App 聚合定义。若公共依赖本身就是独立
OTP Application，并明确拥有表、监督树和启动验证（例如 `wz_id`），则由该依赖 App 自己设置
`use_mn_climber=true`、声明 `mn_climber_table`，消费工程只声明 Application 依赖和运行配置，
不得再次聚合同一张表。

## auto_init开关说明
```erlang
{auto_init, true} % 打开开关(默认)
{auto_init, false} % 关闭开关
```
打开开关之后，`mn_climber` 启动时会检查所有已启用 Application 的模块；模块的
`behavior(behaviour)` 设置为 `mn_climber_table` 会被视为表定义模块，格式如下：
```erlang
-behavior(mn_climber_table).

table_definitions() ->
    [
        {mn_parent, [
            {disc_copies, [node()]},
            {record_name, mn_parent},
            {attributes, record_info(fields, mn_parent)},
            {match, #mn_parent{children = #children{_ = '_'}, _ = '_'}}
        ]}
    ].
```
`mn_climber:definitions/0` 返回启动时收集到的全部定义；内部发现过程会调用所有表定义模块的
`table_definitions/0`。

之后相关函数会获取到`mneisa`数据库里面的所有表然后与代码里面的表定义`mn_climber_table:definitions()`对比,做如下的检查:
* 检查1:如果代码定义里面没有这张表,将会根据代码里的定义创建这个表.
* 检查2:如果数据库的表record数据结构跟代码里的定义不一样,抛出异常.
* 检查3:拿出每一张表里面的第一条数据,然后再拿出代码里面表定义的match项,这是一个自定义的配置,并不是mnesia支持的表配置,在此仅仅是用来检查数据内容是否跟代码定义的一样,其原理利用的是`ets:match_spec_run`检查配置跟内容是否匹配.

以上的检查目的主要是为了mneisa的表内容与代码定义的一致.

## auto_upgrade开关说明
```erlang
{auto_upgrade, true} % 打开开关(默认)
{auto_upgrade, false} % 关闭开关
```
打开开关之后,当本应用启动时会检查所有应用的模块,模块包含名为`mn_climber_upgrade`的attribute会被视为更新操作,格式如下
```erlang
% Name :: atom().
% Requires :: [atom()].
-mn_climber_upgrade({Name, Requires}).

'Name'() -> ok.
```
`Name`是操作的名字,同时也是执行操作的函数名,当操作需要执行的时候,会调用本模块下的与`Name`同名的函数名,因此,这个函数必须导出,参数个数为0,返回值必须为`ok`;
`Requires`是当前操作的前置操作名列表,如果指定了这个值,当前操作将会在`Requires`列表里的操作执行后才会执行当前更新操作.

## 当运行有mnesia的node需要重命名时
未完成
