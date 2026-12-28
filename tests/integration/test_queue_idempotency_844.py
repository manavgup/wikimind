"""Queue admission, retry, and explicit recompile regression tests for #844."""

from __future__ import annotations

from datetime import timedelta
from unittest.mock import MagicMock, patch

import pytest
from sqlmodel import select

from tests.conftest import TEST_USER_ID
from wikimind._datetime import utcnow_naive
from wikimind.jobs import worker as worker_mod
from wikimind.models import IngestStatus, Job, JobStatus, JobType, Source, SourceType


def _sqlite_settings() -> MagicMock:
    settings = MagicMock()
    settings.database_url = "sqlite+aiosqlite://"
    settings.worker.job_timeout = 300
    return settings


async def _seed_source(session_factory, *, status=IngestStatus.PENDING, compiled_at=None):
    async with session_factory() as session:
        source = Source(
            source_type=SourceType.TEXT,
            user_id=TEST_USER_ID,
            title="queue source",
            clean_text="hello queue",
            status=status,
            compiled_at=compiled_at,
        )
        session.add(source)
        await session.commit()
        await session.refresh(source)
        return source.id


@pytest.mark.asyncio
async def test_sqlite_claim_is_idempotent_for_duplicate_submission(session_factory):
    source_id = await _seed_source(session_factory)
    with (
        patch.object(worker_mod, "get_session_factory", return_value=session_factory),
        patch.object(worker_mod, "get_settings", return_value=_sqlite_settings()),
    ):
        first = await worker_mod._claim_compile_job(source_id, TEST_USER_ID, force=False)
        second = await worker_mod._claim_compile_job(source_id, TEST_USER_ID, force=False)

    assert first is not None
    assert second is None
    async with session_factory() as session:
        jobs = (
            await session.exec(select(Job).where(Job.source_id == source_id, Job.job_type == JobType.COMPILE_SOURCE))
        ).all()
        assert len(jobs) == 1
        assert jobs[0].status == JobStatus.RUNNING


@pytest.mark.asyncio
async def test_stale_running_job_is_fenced_and_reclaimed(session_factory):
    source_id = await _seed_source(session_factory, status=IngestStatus.PROCESSING)
    async with session_factory() as session:
        old = Job(
            job_type=JobType.COMPILE_SOURCE,
            status=JobStatus.RUNNING,
            source_id=source_id,
            user_id=TEST_USER_ID,
            started_at=utcnow_naive() - timedelta(hours=1),
        )
        session.add(old)
        await session.commit()
        old_id = old.id

    with (
        patch.object(worker_mod, "get_session_factory", return_value=session_factory),
        patch.object(worker_mod, "get_settings", return_value=_sqlite_settings()),
    ):
        claim = await worker_mod._claim_compile_job(source_id, TEST_USER_ID, force=False)

    assert claim is not None
    new_id, _ = claim
    assert new_id != old_id
    async with session_factory() as session:
        old_row = await session.get(Job, old_id)
        new_row = await session.get(Job, new_id)
        assert old_row is not None and old_row.status == JobStatus.FAILED
        assert new_row is not None and new_row.status == JobStatus.RUNNING


@pytest.mark.asyncio
async def test_compiled_source_skips_automatic_claim_but_force_recompile_claims(session_factory):
    source_id = await _seed_source(
        session_factory,
        status=IngestStatus.COMPILED,
        compiled_at=utcnow_naive(),
    )
    with (
        patch.object(worker_mod, "get_session_factory", return_value=session_factory),
        patch.object(worker_mod, "get_settings", return_value=_sqlite_settings()),
    ):
        assert await worker_mod._claim_compile_job(source_id, TEST_USER_ID, force=False) is None
        forced = await worker_mod._claim_compile_job(source_id, TEST_USER_ID, force=True)

    assert forced is not None
