"""Static test fixture only: all values below are deliberately fake."""
import os

# ruleid: hardcoded-password
DB_PASSWORD = "LAB_ONLY_NOT_A_REAL_PASSWORD"

# ruleid: hardcoded-password
api_key = "LAB_ONLY_NOT_A_REAL_API_KEY"

# ruleid: hardcoded-password
JWT_SECRET = "LAB_ONLY_NOT_A_REAL_SECRET"

# ok: hardcoded-password
runtime_password = os.getenv("APP_RUNTIME_PASSWORD")

# ok: hardcoded-password
APP_NAME = "lab07"

# ok: hardcoded-password
TOKEN_HEADER = "Authorization"
