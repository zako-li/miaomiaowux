#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
妙妙屋X「开心版」离线授权注入器（自包含,不需要 lic_server,不占端口）
=====================================================================
原理:面板的 PRO 授权 = DB 里 system_settings.license_status 这条缓存。
面板启动时会「从数据库恢复」它,只要:
  · entitlement.machine_id == 面板自己算出来的机器码(存在 data/machine-id)
  · entitlement.master_public_key == 面板主控公钥(从 data/mmwx_master.key 私钥推出)
  · 过期时间够远(这里给到 2050)
签名字段给全 0 —— 面板二进制里的「localized ed25519 旁路」补丁会放行(不污染 TLS)。
于是面板每次启动都把这条缓存当成有效授权恢复成 PRO,完全离线、跨机器都对。

用法(在面板服务器上,面板已装好、data 目录已生成):
    python3 mmwx_license_seed.py /opt/mmwx/data/mmwx.db
"""
import base64, hashlib, json, os, sys, time


# --- 无依赖 ed25519 公钥推导(标准 RFC8032:私钥=种子,公钥=clamp(SHA512(种子))·B)---
def ed25519_pub_from_seed(seed):
    q = 2 ** 255 - 19
    L = 2 ** 252 + 27742317777372353535851937790883648493

    def inv(x):
        return pow(x, q - 2, q)

    d = (-121665 * inv(121666)) % q
    I = pow(2, (q - 1) // 4, q)

    def xrecover(y):
        xx = (y * y - 1) * inv(d * y * y + 1)
        x = pow(xx, (q + 3) // 8, q)
        if (x * x - xx) % q != 0:
            x = (x * I) % q
        if x % 2 != 0:
            x = q - x
        return x

    By = (4 * inv(5)) % q
    Bx = xrecover(By)
    B = [Bx % q, By % q]

    def edwards_add(P, Q):
        x1, y1 = P
        x2, y2 = Q
        x3 = (x1 * y2 + x2 * y1) * inv(1 + d * x1 * x2 * y1 * y2) % q
        y3 = (y1 * y2 + x1 * x2) * inv(1 - d * x1 * x2 * y1 * y2) % q
        return [x3 % q, y3 % q]

    def scalarmult(P, e):
        # 迭代版(避免递归深度)
        Q = [0, 1]
        for i in reversed(range(e.bit_length() + 1)):
            Q = edwards_add(Q, Q)
            if (e >> i) & 1:
                Q = edwards_add(Q, P)
        return Q

    h = hashlib.sha512(seed).digest()
    a = 2 ** 254 + sum(2 ** i * ((h[i // 8] >> (i % 8)) & 1) for i in range(3, 254))
    x, y = scalarmult(B, a)
    bits = [(y >> i) & 1 for i in range(255)] + [x & 1]
    return bytes(sum(bits[i * 8 + j] << j for j in range(8)) for i in range(32))

DB = sys.argv[1] if len(sys.argv) > 1 else "/opt/mmwx/data/mmwx.db"
DATA = os.path.dirname(os.path.abspath(DB))

mid_path = os.path.join(DATA, "machine-id")
mkey_path = os.path.join(DATA, "mmwx_master.key")
if not (os.path.exists(mid_path) and os.path.exists(mkey_path)):
    sys.exit("找不到 data/machine-id 或 data/mmwx_master.key(先把面板启动一次让它生成)")

machine_id = open(mid_path).read().strip()
seed = open(mkey_path, "rb").read()[:32]
# 注意:entitlement 里的 master_public_key 用的是 base64url 无填充(和 cert.public_key 的标准 base64 不同)
mpk = base64.urlsafe_b64encode(ed25519_pub_from_seed(seed)).decode().rstrip("=")

LICENSE_KEY = "MMWX-KAIX-OPEN-9999-0001"
lkh = hashlib.sha256(LICENSE_KEY.encode()).hexdigest()
now = int(time.time()); EXP = 2556115199
FEATURES = ["ai", "federation", "multi_user", "premium_theme", "proxy_provider",
            "ddns", "tg_bot", "speed_test", "ip_region", "reality_domains",
            "package", "forward", "share_quota"]
DISP = "开心永久版"
ROOT_PUB = "1mOqVQuZPyeioJVLzG66z+Xdh3AdpdL0JsTmZ2nlEEA="
KEY_ID = "f12e68b6f45e16cb"


def b64url(o):
    return base64.urlsafe_b64encode(
        json.dumps(o, separators=(",", ":"), ensure_ascii=False).encode()).decode().rstrip("=")


ZS = base64.urlsafe_b64encode(b"\x00" * 64).decode().rstrip("=")

ent = {"version": 2, "issuer": "license.miaomiaowux.com", "audience": "mmwx-master",
       "license_id": 1, "license_key_hash": lkh, "machine_id": machine_id,
       "master_public_key": mpk, "plan_name": "perpetual", "plan_display_name": DISP,
       "paid": True, "max_servers": 100000, "max_nodes": 100000, "max_users": 100000,
       "verification_level": 2, "features": FEATURES, "issued_at": now, "expires_at": EXP}
cert = {"version": 1, "issuer": "license.miaomiaowux.com", "key_id": KEY_ID,
        "client_version": "0.6.3", "issued_at": now, "expires_at": EXP, "public_key": ROOT_PUB}
status = {"valid": True, "max_servers": 100000,
          "plan": {"name": "perpetual", "display_name": DISP, "max_servers": 100000,
                   "max_nodes": 100000, "max_users": 100000, "features": FEATURES},
          "last_check": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + ".000000000+00:00",
          "entitlement": b64url(ent) + "." + ZS,
          "signing_key_certificate": b64url(cert) + "." + ZS}

import sqlite3
con = sqlite3.connect(DB)
for k, v in [("license_key", LICENSE_KEY),
             ("license_status", json.dumps(status, separators=(",", ":"), ensure_ascii=False)),
             ("license_time_floor", str(now))]:
    con.execute("DELETE FROM system_settings WHERE key=?", (k,))
    con.execute("INSERT INTO system_settings(key,value) VALUES(?,?)", (k, v))
con.commit()
print("[+] master_public_key =", mpk)
print("[+] machine_id        =", machine_id)
print("[+] 已注入 PRO 授权(开心永久版, 2050 到期)到", DB)
