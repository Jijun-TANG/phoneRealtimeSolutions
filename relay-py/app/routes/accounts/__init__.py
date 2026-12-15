"""The 20 account routes of BUILD_PLAN §6.5: signing in (auth.py) and the account itself (me.py)."""

from fastapi import APIRouter

from . import auth, me

router = APIRouter()
router.include_router(auth.router)
router.include_router(me.router)
