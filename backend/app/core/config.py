from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """
    Central app configuration, loaded from environment variables (see .env.example).

    WHY THIS EXISTS: secrets (DB password, JWT signing key) must never be
    hardcoded in source code — that's the security rule from day one of this
    project. Pydantic reads them from environment variables / a .env file
    instead. In Docker, docker-compose.yml injects these as real env vars;
    locally, a .env file (which is gitignored) does the same job.
    """

    model_config = SettingsConfigDict(env_file=".env", env_file_encoding="utf-8", extra="ignore")

    # Database — defaults to a local SQLite file so you can run/test the API
    # without Docker running. docker-compose.yml overrides this to point at
    # the real MySQL container.
    DATABASE_URL: str = "sqlite:///./enosis_dev.db"

    # JWT
    JWT_SECRET_KEY: str = "CHANGE_ME_IN_PRODUCTION"
    JWT_ALGORITHM: str = "HS256"
    ACCESS_TOKEN_EXPIRE_MINUTES: int = 60 * 24  # 24 hours

    # App & URLs
    APP_NAME: str = "ENOSIS Backend"
    ENV: str = "development"
    API_BASE_URL: str = "http://localhost:8000"
    FRONTEND_APP_BASE_URL: str = "http://localhost:5000"
    APP_BASE_URL: str = "http://localhost:5000"  # Backward compatibility alias for FRONTEND_APP_BASE_URL

    # Displayed on the timetable and other institution-branded screens.
    # Override in .env — this default is a clearly-fake placeholder so
    # nobody accidentally ships it.
    COLLEGE_NAME: str = "Your College Name Here"

    # Document storage (Cloudinary). Left blank by default — every route
    # in api/routes/documents.py checks these are set before attempting
    # an upload, and returns a clear 503 instead of crashing if they're
    # not configured yet. Get these from your Cloudinary dashboard.
    CLOUDINARY_CLOUD_NAME: str = ""
    CLOUDINARY_API_KEY: str = ""
    CLOUDINARY_API_SECRET: str = ""

    # AI assistant (Groq — free tier, fast Llama inference). Same
    # "blank by default, clear 503 if unset" pattern as Cloudinary above.
    # Get a free key from console.groq.com.
    GROQ_API_KEY: str = ""
    GROQ_MODEL: str = "openai/gpt-oss-20b"
    # CO-PO AI helpers also run on Groq first: a vision model reads course screenshots and the
    # "compound" model searches the web for the department's POs/PSOs. Both are free-tier models.
    GROQ_VISION_MODEL: str = "meta-llama/llama-4-scout-17b-16e-instruct"
    GROQ_SEARCH_MODEL: str = "groq/compound"
    AI_REQUEST_TIMEOUT_SECONDS: int = 25

    # Google Gemini (optional second choice, free key from aistudio.google.com). Only used by the CO-PO
    # AI helpers when Groq is not configured or fails. Blank = not used.
    GEMINI_API_KEY: str = ""
    GEMINI_MODEL: str = "gemini-2.5-flash"
    GEMINI_TIMEOUT_SECONDS: int = 90

    # ElevenLabs
    ELEVENLABS_API_KEY: str = ""
    ELEVENLABS_VOICE_ID_FEMALE: str = "21m00Tcm4TlvDq8ikWAM"   # Rachel (default female)
    ELEVENLABS_VOICE_ID_MALE: str = "ErXwobaYiN019PkySvjV"     # Antoni (default male)


    # RESTRICTED: when False, only ADMIN accounts and faculty explicitly
    # granted access via can_manage_timetable can manage/generate timetables.
    OPEN_TIMETABLE_ACCESS: bool = True

    # ─── SMTP Email Dispatch ───────────────────────────────────────────
    # Used by admin faculty onboarding & password-reset flows.
    # Leave blank to use console-only fallback (prints email to server log).
    SMTP_HOST: str = ""
    SMTP_PORT: int = 587
    SMTP_USER: str = ""
    SMTP_PASSWORD: str = ""
    SMTP_USE_TLS: bool = True
    # The "From:" address shown in outgoing emails. Editable at runtime
    # via PUT /admin/settings/email so a production admin can change it
    # without redeploying.
    ADMIN_EMAIL: str = ""


settings = Settings()
