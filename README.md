# Redmine 项目一键迁移插件（redmine_project_migrator）

用于在安装了 Redmine 的两台服务器之间迁移 Redmine **项目数据**（不是迁移数据库或插件文件）。支持直接导出迁移包、在目标端上传迁移包导入，或者从源端填写目标服务器地址和管理员 API 密钥实现一键推送。

## 功能范围

迁移一个 Redmine 项目（可选包含全部子项目），覆盖：

- 项目信息、项目标识、状态、父项目、启用模块、项目自定义字段
- 问题、父子问题、状态、跟踪器、优先级、指派对象、问题分类、目标版本、起止日期、完成度、预估工时
- 问题历史记录（Journal）、问题关联、关注者、工时记录、附件
- 项目成员、成员角色、用户、用户组
- Wiki 页面、Wiki 历史版本与重定向
- 文档、新闻及评论、讨论板与帖子
- 自定义查询、自定义字段、工作流、问题状态、跟踪器、枚举值
- 角色与权限等基础配置

迁移包中的内部 ID 会重新映射，不要求源端与目标端数据库 ID 一致。

## 环境要求

- Redmine `>= 6.0.0`（已在 Redmine 7.0.4 上验证）
- 源服务器和目标服务器都需要安装本插件
- 目标服务器需要启用 REST API，以便在“我的账号”中查看管理员 API 访问密钥
- 如果源项目存在**指派给用户组的问题**，目标服务器需要开启：
  `管理 → 配置 → 问题跟踪 → 允许将问题指派给用户组`（对应设置 `issue_group_assignment`）
  否则导入时会报 `Assignee is invalid`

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
- 目标服务器存在相同项目标识时默认自动重命名（追加后缀），也可选择报错中止。
- 不迁移服务器级别的全局设置、已保存的角色权限差异（按角色名称匹配/创建）、SSO/LDAP 等环境配置。

## 注意事项

- 该插件用于迁移 Redmine 中的**项目数据**，不迁移 Redmine 插件本身、数据库配置或文件系统。
- 真实迁移前建议备份目标数据库，并先在测试环境验证。
- `target_api_key` 会保存在插件配置中；如果不想记住密钥，可在设置中留空或迁移后清理。
- 本仓库不包含任何服务器地址、API 密钥或数据库密码。
