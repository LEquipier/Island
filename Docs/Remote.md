# SSH 与 Docker

打开「设置 → SSH 远程」，添加现有 SSH 配置别名、主机名、`user@host:port` 或 `ssh://user@host:port`。首次连接前，先在自己的终端确认主机身份。可以使用已有的 SSH 密钥或 ControlMaster 会话，跳板机和密钥路径也可以在窗口内填写。其他参数沿用本机 SSH 配置。

## 从发现到连接

1. 点「继续」只读取系统、CPU 架构、CLI 是否存在以及已知配置目录是否存在。可以只保存主机。
2. 按主机选择需要接入的工具。界面会标出检测到的工具。另有 Codex 目录时，填入远端用户目录下的绝对路径。选「只接收状态」会将审批留给原客户端。
3. 点「配置」才会上传随包提供的助手并安装选中的 Hook。远端不需要联网下载。若 Codex 要求确认信任，请在该主机用 `/hooks` 核对命令。
4. 关闭「仅手动连接」且连接已启用时，断开后按递增间隔重试，系统唤醒或再次启动也会恢复。关闭连接开关会停止本机连接。开启「保持远端 Hook 自动更新」时，版本变更后在连接时重新部署。
5. 需卸载时先确保主机可达，从主机菜单选择「移除远程配置」。选「删除主机」还会清理本机记录。受保护或后来被修改的配置可能需要手动处理。请先完成远端清理再删除 Mac 应用。

## 从卡片回到本地终端

已配置的 SSH 主机可以在应用的主机菜单中复制登录命令，也可在本地终端运行以下命令。

~~~sh
~/.island/bin/island ssh list
~/.island/bin/island ssh my-server
~~~

登录时会在这一个远程交互 shell 中设置随机的 `ISLAND_TERMINAL_ID`。启动的工具继承该值时，收到事件的 Mac 会查找本机注册的终端，复核其 SSH 进程号、启动时间和当前用户，再使用本地标签页或分栏信息定位。多个同名主机请使用 `list` 给出的 UUID。已经存在的远端 tmux 服务可能没有继承标识。使用其他 SSH 客户端登录时仍能收事件，缺少可信定位信息时不能保证切回原标签。

## 工作方式

- 主应用使用系统 OpenSSH 的标准输入输出与远端助手通信。远端 CLI 通过用户级 Unix socket 连接助手。没有常驻本地 TCP 监听端口。
- 助手支持 macOS、Linux、FreeBSD 的 arm64 和 amd64。兼容 POSIX shell，远端用户目录只支持由英数字、下划线、点、连字符和斜杠组成的路径。部署需要可执行的用户目录。服务器使用受限 shell 或禁用远端命令时无法使用此模式。
- 远端使用 `~/.island/bin/island-remote`、`~/.island/run/` 和 `~/.island/remote/`。回滚记录可能包含原配置，目录应只对该用户可见。多个 Mac 可连接同一用户，但该用户的 Hook 共享同一份配置。最后一次部署的选择适用于全部连接。
- 会话与工具内容通过你选择的 SSH 连接传输。远端 PID 和终端路径不会解释成本机进程。断开连接、请求过期或未取得答复时不生成允许决策。远程落盘操作由用户点击「配置」或明确启用的自动更新触发。
- 远端额度默认关闭。开启时仅从 Claude 或 Codex 的事件、受支持的会话 JSONL 末尾提取已有的百分比、窗口与重置时间。没有读数时不会代为登录。
- Docker 支持本机和 SSH 主机的运行中容器。通过 `docker exec -i` 直接运行容器内助手，容器需要包含 sh 和常用系统命令，并允许写入用户目录。容器重建后需要重新配置。未实现供任意图形 SSH 客户端使用的独立 TCP 中转。

## 本机验证

~~~sh
Scripts/remote.sh
swift test --filter IslandRemoteTests
python3 Tests/RemoteIntegration/check.py .build-remote/island-remote-darwin-arm64 dist/Island.app/Contents/Resources/Remote/hooks.json
~~~

命令使用临时 HOME、进程管道、Unix socket 和模拟会话。Intel Mac 请将最后一条命令的文件名换成 `island-remote-darwin-amd64`。这些检查不会登录远程服务器。
