{
  "log": {
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log",
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "hy2-xr",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "hysteria",
      "settings": {
        "version": 2,
        "users": [
          {
            "auth": "@@HY2_PASSWORD@@",
            "email": "personal"
          }
        ]
      },
      "streamSettings": {
        "method": "hysteria",
        "security": "tls",
        "tlsSettings": {
          "alpn": [
            "h3"
          ],
          "certificates": [
            {
              "certificateFile": "@@CERT_DIR@@/fullchain.pem",
              "keyFile": "@@CERT_DIR@@/key.pem"
            }
          ]
        },
        "hysteriaSettings": {
          "version": 2,
          "udpIdleTimeout": 60
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ],
        "metadataOnly": false
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {}
    },
    {
      "tag": "warp-official",
      "protocol": "socks",
      "settings": {
        "address": "127.0.0.1",
        "port": 40000
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole",
      "settings": {}
    }
  ],
  "routing": {
    "domainStrategy": "IPOnDemand",
    "rules": [
      {
        "type": "field",
        "inboundTag": [
          "@@INBOUND_TAGS@@"
        ],
        "ip": [
          "10.0.0.0/8",
          "172.16.0.0/12",
          "192.168.0.0/16",
          "127.0.0.0/8",
          "169.254.0.0/16",
          "fc00::/7",
          "fe80::/10"
        ],
        "outboundTag": "block"
      },
      {
        "type": "field",
        "inboundTag": [
          "@@INBOUND_TAGS@@"
        ],
        "domain": [
          "@@AI_DOMAINS@@"
        ],
        "network": "udp",
        "outboundTag": "block"
      },
      {
        "type": "field",
        "inboundTag": [
          "@@INBOUND_TAGS@@"
        ],
        "domain": [
          "@@AI_DOMAINS@@"
        ],
        "network": "tcp",
        "outboundTag": "warp-official"
      }
    ]
  }
}
