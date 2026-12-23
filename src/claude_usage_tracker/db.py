"""claumon SQLite 資料庫存取（唯讀），供 import-claumon 使用。"""
from __future__ import annotations

import os
import sqlite3
import sys


def default_db_path() -> str:
    """claumon 預設資料庫位置 ~/.claumon/usage.db。"""
    return os.path.join(os.path.expanduser("~"), ".claumon", "usage.db")


def connect_ro(db_path: str) -> sqlite3.Connection:
    """以唯讀模式開啟資料庫，避免干擾正在運行的 claumon 服務。"""
    if not os.path.exists(db_path):
        sys.exit(f"[錯誤] 找不到資料庫：{db_path}")
    return sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
