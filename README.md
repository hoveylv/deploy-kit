# deploy-kit —— 海关内部项目部署标准

一套脚本 + 一套钩子，所有 Java + Vue 项目共用。

**通用逻辑在 `scripts/*.sh`（可覆盖升级），项目差异在 `scripts/conf/` 和 `scripts/hooks/`（永不覆盖）。**

> 版本号写在每个脚本头部的 `# deploy-kit vX.Y.Z`，`grep` 一下就知道谁落后。

---

## 一、项目结构

```text
<project>/
├── web/          前端源码（Vue 3 + Vite）
├── service/      后端源码（Java 8 + Spring Boot）
├── doc/ 或 docs/ 文档源码（可选，VitePress）
└── scripts/
    ├── package.sh           ← kit 覆盖（通用）
    ├── release.sh           ← kit 覆盖
    ├── deploy.sh            ← kit 覆盖
    ├── rollback.sh          ← kit 覆盖
    ├── start.sh / stop.sh   ← kit 覆盖
    ├── setup-gitbash-env.sh ← kit 覆盖
    ├── conf/                ← 永不覆盖（项目自己的值）
    │   ├── project.env
    │   ├── test.env
    │   └── prod.env
    └── hooks/               ← 永不覆盖（项目自己的逻辑）
        ├── pre-check.sh     可选：部署前预检（失败即退出，服务不动）
        ├── after-build.sh   可选：构建后、打包前
        └── after-start.sh   可选：启动并健康检查通过后
```

### 钩子契约

三个钩子都是可选的，脚本发现就执行，**非 0 退出即视为失败**。
钩子通过环境变量拿参数，不需要命令行传参。

| 钩子 | 谁调用 | 什么时候 | 可用变量 |
|------|--------|----------|----------|
| `pre-check.sh` | `deploy.sh` | 停服务**之前** | `DEPLOY_ROOT` `DEPLOY_ENV` `PROFILE` `PKG` |
| `after-build.sh` | `release.sh` | 前端/文档/后端都构建完，打包前 | `ROOT` `STAGE` `DEPLOY_ENV` `PROFILE` `CONSUL_IP` `APP_PORT` |
| `after-start.sh` | `deploy.sh` | 启动 + 健康检查通过后 | `DEPLOY_ROOT` `DEPLOY_ENV` `PROFILE` `TS` `BACKUP_DIR` `OWNER` `PKG` |

典型用法：

- info：`after-build.sh` 里改 `web/config.js` 的 `FRAME_HOME`、把 `db/*.sql` 拷进 `service/db/`
- 任何项目：`pre-check.sh` 里检查数据库连通性、磁盘空间
- nginx **不用写钩子**，`HAS_NGINX=1` 时 `deploy.sh` 内置处理，见下节

### nginx：一个项目一个片段

服务器主配置里**一次性**加一行，之后任何项目发布都不碰主配置：

```nginx
include /usr/local/nginx/conf/conf.d/*.conf;
```

`HAS_NGINX=1` 时 `deploy.sh` 自动：

1. 备份旧片段到 `backup/nginx/<文件名>.bak.<TS>`
2. 覆盖 `NGINX_CONF`（就是 `conf.d/<app>.conf`）
3. `nginx -t` 校验，失败自动回滚旧片段并退出
4. `nginx -s reload` 热加载（不重启进程）

没权限写、找不到 nginx 可执行文件时跳过并打印手工命令；`--skip-nginx` 强制跳过。

**两个必须守的约束**：

- upstream 名字带项目前缀（`logi_backend` / `info_backend`）——重名会让**所有项目**一起 `nginx -t` 失败
- 端口手动分配且不能撞——撞了同样整体 reload 失败

---

---

## 二、服务器目录

```text
/home/<user>/                      ← 部署根（DEFAULT_ROOT）
├── web/<app>-data-web             前端静态文件
├── service/<app>-data-service     后端：jar、lib、start.sh、stop.sh、nohup.out
├── doc/<app>-docs                 文档静态文件（可选）
├── upload/                        用户上传，**永不备份、永不回滚**
├── backup/
│   ├── web/<name>.bak.<TS>
│   ├── service/<name>.bak.<TS>
│   ├── doc/<name>.bak.<TS>
│   └── nginx/<conf>.bak.<TS>
└── rollback/<app>-rollback.sh     部署时生成，参数已固化
```

- 六件套（`web` `service` `doc` `upload` `backup` `rollback`）由脚本自动创建，不用手工建。
- 备份**不堆在** `web/`、`service/`、`doc/` 里。
- `upload/` 绝不纳入备份和回滚——覆盖它就是丢用户数据。

---

## 三、配置文件

### `scripts/conf/project.env` —— 项目级

```bash
APP_NAME=myapp                                   # 进程匹配、安装包名、回滚脚本名
APP_TITLE=示例应用                             # 输出用
JAR_NAME=myapp-data-service.jar
WEB_DIRNAME=web/myapp-data-web                   # 相对部署根
SVC_DIRNAME=service/myapp-data-service
DOC_DIRNAME=doc/myapp-docs                       # 没有文档就留空
HAS_DOC=1
HAS_NGINX=1                                     # 0 = 不管理 nginx
NGINX_CONF=/usr/local/nginx/conf/conf.d/myapp.conf
DEFAULT_ROOT=/home/CHANGE_ME
```

### `scripts/conf/test.env` / `prod.env` —— 环境级

```bash
SPRING_PROFILE=dev          # 对应 application-<profile>.yml
CONSUL_IP=<测试环境 Consul IP>
CONSUL_PORT=8500
APP_PORT=17004              # 端口手动分配，各项目自己定
BUILD_OVERLAY=1             # 1 = 构建时必须按环境覆盖 classpath 配置
```

**端口不搞统一表**，每个项目自己在 `conf/*.env` 里定，写清楚就行。

---

## 四、环境区分

环境只有两个：**`test` / `prod`**。`dev` 只是本地 IDEA 用的 profile，不出包。

| 环节 | 约定 |
|------|------|
| 打包 | `release.sh --test` 或 `--prod`，**不带参数直接失败** |
| 产物名 | `<app>-install-<test\|prod>-YYYYMMDD-HHMM.sh` |
| 包内 | `BUILD.txt` 记录 env / profile / consul / 端口 / 目录名 |
| 部署 | 安装包把 `BUILD.txt` 的值 export 给 `deploy.sh`；命令行 `--test/--prod` 与包内 env 不一致时**拒绝执行** |
| 运行 | 一律 `-Dspring.profiles.active=<profile>`，`application.yml` 的 `active` 只作本地默认值 |
| 备份 | 目录不分环境，但每份后端备份写一个 `env` 文件；回滚默认沿用该备份的环境 |

**例外**：SDK 硬编码读 classpath 的项目（如 H4A 的 `config/sdk-config.yml`）必须按环境打包。
这类项目在 `conf/*.env` 写 `BUILD_OVERLAY=1`，`release.sh` 会校验 `application.yml` 的 `active`
与 `--test/--prod` 一致，不一致拒绝出包。

---

## 五、脚本契约

| 脚本 | 在哪跑 | 作用 |
|------|--------|------|
| `package.sh` | 外网 | 源码 tar（排除依赖、构建产物），拷到内网 |
| `setup-gitbash-env.sh` | 内网 Windows，一次 | 把 JDK / Maven 写进 Git Bash |
| `release.sh` | 内网 Windows | 构建前端/文档/后端 → 出自解压安装包 |
| `deploy.sh` | 服务器 | **正常不手动跑**，由安装包调用 |
| `rollback.sh` | 服务器 | 一键回滚，部署时固化到 `<根>/rollback/<app>-rollback.sh` |
| `start.sh` / `stop.sh` | 服务器服务目录 | 启停 jar，`start.sh [consul_ip] [consul_port] [acl_token] [profile]` |

### 常用命令

```bash
# 打包（必须带环境）
bash scripts/release.sh --test
bash scripts/release.sh --prod

# 服务器部署
bash myapp-install-test-20261208-1638.sh
sudo bash myapp-install-test-20261208-1638.sh     # 需要写 nginx 片段时

# 回滚
bash /home/<user>/rollback/myapp-rollback.sh
bash /home/<user>/rollback/myapp-rollback.sh --list
bash /home/<user>/rollback/myapp-rollback.sh --to 20261208-163800
bash /home/<user>/rollback/myapp-rollback.sh --no-start
```

### deploy.sh 参数

```text
--test | --prod        环境（与包内 BUILD.txt 不一致则拒绝）
--profile <p>          Spring profile
--root <目录>          部署根，默认 DEFAULT_ROOT
--web-dir/--svc-dir/--doc-dir/--backup-dir/--rollback-dir
--port <port>          健康检查端口
--keep <n>             备份保留份数，默认 3
--no-start             只替换文件，不启动
--no-auto-rollback     健康检查失败不自动回滚
--skip-nginx           不覆盖 nginx 片段
--web-only/--docs-only/--svc-only
```

---

## 六、备份与回滚语义

- **同一次部署共用一个时间戳** `TS`。前端、后端、文档、nginx 的备份名全部用 `TS`，
  回滚时不会出现「前端是 10:00 的、后端是 10:01 的」。
- 备份名：`<名字>.bak.<TS>`；回滚时当前版本转成 `<名字>.failed.<TS2>`。
- `.bak.` 和 `.failed.` **各保留最近 3 份**，更早的自动清理。
- 后端备份是**整个 service 目录**（jar + lib + start.sh + db），不只 jar——
  否则 lib 变了而回滚只换 jar，会留下新 lib 配旧 jar。
- **文档只备份不回滚**：文档错版手动 `mv` 处理。
- 回滚范围：前端 + 后端。`upload/` 永不参与。

---

## 七、失败语义

**先校验、后动手。** 路径、权限、环境、包内容任一不过就退出，服务保持原样，
不会出现「服务已停、jar 已换、Java 没起来」的 503。

健康检查：启动后 60 秒内探测端口，探测不到就**自动回滚**到本次备份，
再检查一次；仍然失败则报错并打印 `nohup.out` 末尾，退出码非 0。

运行用户：`RUN_USER` > 服务目录属主。属主是 root 就以 root 运行
（测试机常是 root 直接登录，正式机也可能 `su -` 到 root），**只提示不拦**——
拦下来会变成「服务已停、jar 已换、Java 没起来」。

---

## 八、新项目接入

```bash
bash deploy-kit/scaffold.sh ~/Desktop/myapp
bash deploy-kit/scaffold.sh ~/Desktop/myapp --port 17006 --doc 0 --nginx 0
```

会做四件事：

1. 拷 `scripts/*.sh` 到新项目（已存在则跳过，`--force` 覆盖）
2. 拷 `hooks/*.example` 到 `scripts/hooks/`（带 `.example`，不改名不生效）
3. 生成 `scripts/conf/{project,test,prod}.env`（已存在不覆盖）
4. 打印需要手填的项

然后：

1. 填 `conf/project.env`（APP_NAME、目录名、jar 名、有没有 doc/nginx）
2. 填 `conf/test.env`、`conf/prod.env`（Consul、端口、profile）
3. 需要项目特有逻辑就写 `hooks/`（前端运行时配置、额外静态文件等）
4. `bash scripts/release.sh --test`

---

## 九、升级

`deploy-kit` 是母本，项目里的是副本。

```bash
# 看谁落后
grep -h 'deploy-kit v' */scripts/*.sh | sort | uniq -c

# 升级某个项目：只覆盖脚本，不动 conf/ 和 hooks/
cp ~/Desktop/deploy-kit/scripts/*.sh <project>/scripts/
```

- `scripts/*.sh` —— 通用逻辑，升级时**整体覆盖**
- `scripts/conf/` —— 项目值，**永不覆盖**
- `scripts/hooks/` —— 项目逻辑，**永不覆盖**

新增项目差异化需求时，优先加钩子，不要把项目逻辑写进 `deploy.sh`——
写进去下次升级就被冲掉了。

---

## 十、不做的事

- **不做跨仓库共享文件**：内网、多仓库、无 submodule，共享物理文件的结果是改一次同步三次。
- **不统一端口号**：各项目自己分配。
- **不纳管 `upload/`**：用户数据不参与任何自动化。
- **不改 Node / PM2 老项目**：技术栈不同，实现没法共用，只对齐命令行和输出即可。
