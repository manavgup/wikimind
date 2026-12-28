"""Compilation must not publish an incomplete article on persistence failure."""

import os
import uuid
from pathlib import Path
from unittest.mock import AsyncMock, patch

import pytest
from sqlalchemy import text
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine
from sqlmodel import SQLModel, select
from sqlmodel.ext.asyncio.session import AsyncSession

from tests.conftest import TEST_USER_ID
from tests.unit.test_engine_compiler import _compiler_for, _make_source, _result
from wikimind.models import (
    Article,
    ArticleSource,
    CompiledClaim,
    IngestStatus,
    Job,
    JobStatus,
    JobType,
    Provider,
    Source,
    User,
)
from wikimind.storage import get_wiki_storage


async def test_first_compile_failure_rolls_back_and_retry_succeeds(db_session, tmp_path):
    compiler = _compiler_for(tmp_path)
    source = await _make_source(db_session)
    source_id, user_id = source.id, source.user_id
    with (
        patch.object(compiler, "_persist_claims", new=AsyncMock(side_effect=RuntimeError("claims failed"))),
        pytest.raises(RuntimeError, match="claims failed"),
    ):
        await compiler.save_article(_result(), source, db_session)
    await db_session.rollback()

    stored = await db_session.get(Source, source_id)
    assert stored is not None
    assert stored.compiled_at is None
    assert stored.status != IngestStatus.COMPILED
    assert (await db_session.exec(select(Article))).all() == []
    assert (await db_session.exec(select(ArticleSource))).all() == []

    article = await compiler.save_article(_result(), stored, db_session)
    assert stored.status == IngestStatus.COMPILED
    assert len((await db_session.exec(select(Article))).all()) == 1
    assert len((await db_session.exec(select(CompiledClaim))).all()) == 1
    assert Path(article.file_path).name == f"{article.slug}.md"
    assert await get_wiki_storage(user_id).exists(article.file_path)


async def test_failed_recompile_keeps_previous_article_and_file(db_session, tmp_path):
    compiler = _compiler_for(tmp_path)
    compiler._last_provider_used = Provider.ANTHROPIC
    source = await _make_source(db_session)
    source_id = source.id
    article = await compiler.save_article(_result(concepts=["before"]), source, db_session)
    article_id, old_path = article.id, article.file_path
    storage = get_wiki_storage(source.user_id)
    old_content = await storage.read(old_path)

    with (
        patch.object(compiler, "_persist_claims", new=AsyncMock(side_effect=RuntimeError("claims failed"))),
        pytest.raises(RuntimeError, match="claims failed"),
    ):
        await compiler.save_article(_result(concepts=["after"]), source, db_session)
    await db_session.rollback()

    saved = await db_session.get(Article, article_id)
    stored = await db_session.get(Source, source_id)
    assert saved is not None and stored is not None
    assert saved.file_path == old_path
    assert await storage.read(old_path) == old_content
    assert len((await db_session.exec(select(CompiledClaim))).all()) == 1

    replaced = await compiler.save_article(_result(concepts=["after"]), stored, db_session)
    assert replaced.id == article_id
    assert len((await db_session.exec(select(Article))).all()) == 1
    assert len((await db_session.exec(select(CompiledClaim))).all()) == 1
    assert Path(replaced.file_path).name == f"{replaced.slug}.md"
    assert not await storage.exists(old_path)


async def test_stale_compile_job_is_rejected_before_file_write(db_session, tmp_path):
    compiler = _compiler_for(tmp_path)
    source = await _make_source(db_session)
    job = Job(
        id=str(uuid.uuid4()),
        job_type=JobType.COMPILE_SOURCE,
        status=JobStatus.FAILED,
        source_id=source.id,
        user_id=source.user_id,
    )
    db_session.add(job)
    await db_session.commit()
    source.__dict__["_compile_job_id"] = job.id
    with pytest.raises(RuntimeError, match="stale compile job"):
        await compiler.save_article(_result(), source, db_session)
    assert (await db_session.exec(select(Article))).all() == []
    assert await get_wiki_storage(source.user_id).list() == []


@pytest.mark.postgres
@pytest.mark.skipif(not os.environ.get("WIKIMIND_TEST_POSTGRES_URL"), reason="PostgreSQL URL not set")
async def test_postgres_first_compile_failure_and_retry(tmp_path):
    url = os.environ["WIKIMIND_TEST_POSTGRES_URL"]
    schema = f"compile_844_{uuid.uuid4().hex}"
    admin = create_async_engine(url)
    async with admin.begin() as conn:
        await conn.execute(text(f'CREATE SCHEMA "{schema}"'))
    engine = create_async_engine(url, connect_args={"server_settings": {"search_path": schema}})
    try:
        async with engine.begin() as conn:
            await conn.run_sync(SQLModel.metadata.create_all)
        factory = async_sessionmaker(engine, class_=AsyncSession, expire_on_commit=False)
        async with factory() as session:
            session.add(
                User(
                    id=TEST_USER_ID,
                    email="test@example.com",
                    name="Test",
                    auth_provider="jwt",
                    auth_provider_id=TEST_USER_ID,
                )
            )
            await session.commit()
            await test_first_compile_failure_rolls_back_and_retry_succeeds(session, tmp_path)
    finally:
        await engine.dispose()
        async with admin.begin() as conn:
            await conn.execute(text(f'DROP SCHEMA "{schema}" CASCADE'))
        await admin.dispose()
