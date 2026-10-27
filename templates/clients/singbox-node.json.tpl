{
  "outbounds": [
    {
      "type": "hysteria2",
      "tag": "@@NODE_NAME@@",
      "server": "@@SERVER_IP@@",
      "server_port": @@HY2_PORT@@,
      @@SB_UP@@
      @@SB_DOWN@@
      "password": "@@HY2_PASSWORD@@",
      "tls": {
        "enabled": true,
        "server_name": "@@DOMAIN@@",
        "insecure": false,
        "alpn": ["h3"]
      }
    }
  ]
}
