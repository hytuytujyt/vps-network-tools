# 开发与打包说明

根目录的 `install_reality.sh` 保留为面向用户的单文件一键安装脚本；日常开发和排查维护在 `src/` 与 `tools/` 中进行。

## 目录结构

```text
vps-network-tools/
├── install_reality.sh          # 自动打包生成的单文件脚本（请勿直接手改）
├── README.md                   # 面向最终用户的使用说明
├── AGENTS.md                   # AI 编码助手协作约定
├── docs/
│   └── DEVELOPMENT.md          # 本文档（模块结构、打包与测试）
├── src/                        # 按职责拆分的安装器模块（按文件名顺序拼接）
├── tools/                      # 独立拆出的 Python 与运行时辅助脚本
├── scripts/
│   └── build.sh                # 打包与一致性校验脚本
├── tests/
│   └── unit_tests.sh           # 基于 INSTALLER_SOURCE_ONLY=1 的单元测试
└── .github/workflows/
    └── build-and-check.yml     # CI：语法检查、shellcheck、多发行版容器测试与自动重打
```

## 模块拼接机制

1. `scripts/build.sh` 按文件名排序读取 `src/*.sh`；
2. 遇到独占一行的 `# @@EMBED:tools/...@@` 占位符时，原样嵌入 `tools/` 下对应文件的内容；
3. 每个 `src/*.sh` 顶部均标注了 `Reads:`、`Writes:`、`Provides:`，用于约束跨模块共享的全局状态变量。

## 本地打包与检查

在 Linux / macOS / WSL 下修改 `src/` 或 `tools/` 后，执行：

```sh
bash scripts/build.sh            # 重新生成 install_reality.sh
bash scripts/build.sh --check    # 校验 install_reality.sh 与源码是否一致
bash -n install_reality.sh src/*.sh tools/*.sh scripts/*.sh tests/*.sh
python3 -m py_compile tools/*.py
bash tests/unit_tests.sh
```

## GitHub Actions 自动化

每次提交到 `main` 或发起 Pull Request 时，`.github/workflows/build-and-check.yml` 会自动执行：

- `scripts/build.sh` / `--check` 打包一致性验证；
- `bash -n`、`shellcheck`、`python3 -m py_compile` 静态检查；
- 多发行版 Docker 容器矩阵测试（`ubuntu:24.04`、`debian:stable-slim`、`alpine:latest`），覆盖 GNU 与 BusyBox 环境下的核心逻辑与低内存路径检查；
- 若在 `main` 分支直接修改了 `src/` 或 `tools/` 且全部检查通过，CI 会自动以 `chore: rebuild install_reality.sh [skip ci]` 提交更新后的 `install_reality.sh`。
