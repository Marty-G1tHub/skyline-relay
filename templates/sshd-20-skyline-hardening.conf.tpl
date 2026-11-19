# skyline-relay: sshd 加固（不改认证方式 / PermitRootLogin；你不使用 SSH 隧道，所以禁转发）
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 60
ClientAliveCountMax 3
AllowTcpForwarding no
AllowAgentForwarding no
PermitTunnel no
