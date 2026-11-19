# skyline-relay: JOURNAL_MAX 非空时安装（journald 日志上限，省磁盘/内存）
[Journal]
SystemMaxUse=@@JOURNAL_MAX@@
RuntimeMaxUse=@@JOURNAL_MAX@@
