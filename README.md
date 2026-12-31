# Redmine 项目一键迁移插件（redmine_project_migrator）

当前版本：**1.1.3**

用于在安装了 Redmine 的两台服务器之间迁移 Redmine **项目数据**（不是迁移数据库或插件文件）。支持直接导出迁移包、在目标端上传迁移包导入，或者从源端填写目标服务器地址和管理员 API 密钥实现一键推送。

## 功能范围

迁移一个 Redmine 项目（可选包含全部子项目），覆盖：

- 项目信息、项目标识、状态、父项目、启用模块、项目自定义字段
- 问题、父子问题、状态、跟踪器、优先级、指派对象、问题分类、目标版本、起止日期、完成度、预估工时
- 问题历史记录（Journal）、问题关联、关注者、工时记录、附件
- 项目成员、成员角色、用户、用户组
- Wiki 页面、Wiki 历史版本与重定向
- 文档、新闻及评论、讨论板与帖子
- 自定义查询（含项目内查询与全局自定义查询）、自定义字段、工作流、问题状态、跟踪器、枚举值
- 角色与权限等基础配置
- 常用界面与工作流设置（问题列表默认列、项目列表展示方式、每页显示条数、工作日与日期格式等）
- 问题与日志编号：目标库中对应 ID 未被占用时优先保留源端的问题编号和 Journal ID，并重置自增序列，方便与源端截图、文档中的编号保持一致
- 用户登录密码：同步源端所有注册用户的 `hashed_password`、`salt`、`must_change_passwd` 及密码修改时间，目标端同名账号可以直接使用源端密码登录

迁移包中的内部关联 ID 会重新映射，不要求源端与目标端数据库 ID 一致；问题编号与 Journal ID 在目标库允许时会优先原样保留。

## 环境要求

- Redmine `>= 6.0.0`（已在 Redmine 7.0.4 上验证）
- 源服务器和目标服务器都需要安装本插件
- 目标服务器需要启用 REST API，以便在“我的账号”中查看管理员 API 访问密钥
- 如果源项目存在**指派给用户组的问题**，目标服务器需要开启：
  `管理 → 配置 → 问题跟踪 → 允许将问题指派给用户组`（对应设置 `issue_group_assignment`）
  否则导入时会报 `Assignee is invalid`
- 密码哈希迁移要求源端和目标端 Redmine 使用相同的密码哈希算法（同为 Redmine 6/7 时兼容）

## 安装

将仓库内容放到 Redmine 的 `plugins/redmine_project_migrator` 目录，然后重启 Redmine。

### 本地安装

```bash
cd /path/to/redmine/plugins
git clone <repo-url> redmine_project_migrator
cd /path/to/redmine
bundle exec rails redmine:plugins:migrate RAILS_ENV=production
# 重启 Redmine
```

本插件不包含数据库迁移文件，通常不需要执行 `redmine:plugins:migrate`。

### Docker Compose 安装

`docker-compose.yml` 中保持插件目录挂载：

```yaml
volumes:
  - ./plugins:/usr/src/redmine/plugins
```

将插件放到 `./plugins/redmine_project_migrator` 后执行：

```bash
docker compose restart redmine
```

## 使用方式

### 方式一：源端一键推送到目标服务器（推荐）

1. 用管理员账号登录**目标服务器** Redmine。
2. 打开右上角“我的账号”，复制“API 访问密钥”。
3. 用管理员账号登录**源服务器** Redmine，进入“管理 → 项目一键迁移”。
4. 选择要迁移的项目，按需勾选“包含全部子项目”“包含 Wiki、文档、新闻、讨论区、时间记录等扩展数据”。
5. 填写：
   - **目标服务器地址**：例如 `http://192.168.1.20:3000`，不要带 `/projects`
   - **目标服务器管理员 API 密钥**：目标服务器管理员账号的 API 访问密钥（不是登录密码）
6. 点击“一键推送到目标服务器”。

### 方式二：导出迁移包后到目标端导入

1. 源端“管理 → 项目一键迁移”选择项目，点击“导出并下载迁移文件”。
2. 目标端“管理 → 项目一键迁移”上传 zip 迁移包并导入。

### 方式三：命令行/API

插件提供以下接口，均使用 `X-Redmine-API-Key` 请求头，且要求管理员账号：

- `GET /project_migrations/api/ping`：检查插件和目标服务器是否可用
- `POST /project_migrations/api/import?filename=xxx.zip`：上传迁移包（`Content-Type: application/zip`）

请求头 `X-Migrator-Options` 可传入 JSON 选项，例如：

```json
{
  "rewrite_issue_refs": true,
  "identifier_conflict": "rename",
  "create_missing_users": true,
  "create_missing_config": true
}
```

## 兼容性说明

- 支持导入旧版插件导出的迁移包格式（自动通过 `LegacyAdapter` 转换）。
- 支持保留源端的历史问题编号引用重写。
- 默认优先保留源端问题编号与 Journal ID；如果目标库对应 ID 已被占用，则自动回退到目标库自增编号。
- 目标服务器存在相同项目标识时默认自动重命名（追加后缀），也可选择报错中止。
- 不迁移服务器级敏感环境配置（`host_name`、`protocol`、邮件设置、认证密钥等）、已保存的角色权限差异（按角色名称匹配/创建）、SSO/LDAP 等环境配置；常用界面展示和工作流白名单设置会同步。

## 注意事项

- 该插件用于迁移 Redmine 中的**项目数据**，不迁移 Redmine 插件本身、数据库配置或文件系统。
- 真实迁移前建议备份目标数据库，并先在测试环境验证。
- **1.1.3 起迁移包会包含用户密码哈希和盐值（不是明文密码）**，请妥善保管迁移包文件，迁移完成后及时删除或限制访问。
- 导入 1.1.3 迁出的包时，目标端同名账号（包括 `admin`）的密码会被同步为源端密码；如只迁移部分数据请先确认影响范围。
- `target_api_key` 会保存在插件配置中；如果不想记住密钥，可在设置中留空或迁移后清理。
- 本仓库不包含任何服务器地址、API 密钥或数据库密码。

## 更新日志

### 1.1.3

- 导出并导入用户登录凭据（`hashed_password`、`salt`、`must_change_passwd`、`passwd_changed_on`）。
- 导出范围覆盖全部注册用户（包括管理员 `admin`），导入时同时更新已存在同名账号和新创建账号的密码哈希。
- 密码哈希导入后，目标端用户可直接使用源端修改后的密码登录，不再因随机临时密码而提示“无效密码”。
- 迁移包包含密码哈希与盐值，请按敏感文件保管。

### 1.1.2

- 导出/导入全局及项目内自定义查询，并保留查询类型、可见性、筛选条件、列设置与所属用户。
- 同步问题列表默认列、项目列表展示方式、每页显示条数、日期格式等常用显示与工作流设置。
- 导入时默认优先保留源端问题编号与 Journal ID，并重置对应自增序列。
- 修复多项目迁移覆盖不完整、迁移后界面列表列配置与自定义查询不一致等问题。
