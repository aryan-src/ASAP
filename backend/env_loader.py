import logging
import os
from pathlib import Path
from typing import Optional

from dotenv import load_dotenv

logger = logging.getLogger(__name__)

BACKEND_DIR = Path(__file__).resolve().parent


def load_backend_env() -> Optional[Path]:
    """
    Load environment variables from backend/.env (resolved relative to backend/
    so uvicorn works from any working directory). Falls back to backend/.env.txt
    if macOS TextEdit saved the file with a hidden .txt extension.
    """
    if os.getenv("ASAP_USE_LOCAL_MOCK", "").strip().lower() in ("1", "true", "yes"):
        return None

    env_file = BACKEND_DIR / ".env"
    txt_file = BACKEND_DIR / ".env.txt"

    if env_file.exists():
        if txt_file.exists() and txt_file.stat().st_mtime > env_file.stat().st_mtime:
            logger.warning(
                "backend/.env.txt is newer than backend/.env. "
                "Edit backend/.env directly (not .env.txt) so updated keys take effect."
            )
        load_dotenv(env_file, override=False)
        return env_file

    if txt_file.exists():
        logger.warning(
            "backend/.env not found; loading fallback backend/.env.txt. "
            "Rename backend/.env.txt to backend/.env."
        )
        load_dotenv(txt_file, override=False)
        return txt_file

    if os.getenv("SUPABASE_URL"):
        logger.info("No local backend/.env file; using process environment variables.")
    else:
        logger.warning("No backend/.env found; backend will use in-memory fallback mode.")
    return None
