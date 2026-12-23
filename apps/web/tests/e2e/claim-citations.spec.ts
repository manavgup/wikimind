import { test, expect, type Page } from "@playwright/test";
import type { ArticleResponse, ArticleSourceRef, SourceSpanResponse } from "../../src/types/api";
import type { ArticleClaimsResponse, ArticleCitationsResponse } from "../../src/api/wiki";
import { indexClaimSpans } from "../../src/components/wiki/citationUtils";

const now = "2026-06-01T00:00:00Z";
const sources: ArticleSourceRef[] = [
  { id: "source-one", source_type: "text", title: "Source one", source_url: null, ingested_at: now },
  { id: "source-two", source_type: "text", title: "Source two", source_url: null, ingested_at: now },
];
const article: ArticleResponse = {
  id: "article-one",
  slug: "citation-fixture",
  title: "Citation fixture",
  summary: null,
  confidence: "sourced",
  confidence_score: 0.9,
  linter_score: null,
  page_type: "source",
  source_count: 2,
  backlink_count: 0,
  created_at: now,
  updated_at: now,
  content: "# Example article",
  backlinks_in: [],
  backlinks_out: [],
  concepts: [],
  tags: [],
  sources,
  manually_edited: false,
  edited_at: null,
  is_stub: false,
};

const claims: ArticleClaimsResponse = {
  article_id: article.id,
  article_title: article.title,
  article_confidence_score: 0.9,
  claims: [
    {
      id: "anchored-claim",
      text: "An anchored claim",
      source_ids: ["source-one", "source-two"],
      confidence_level: "sourced",
      confidence_score: 0.9,
      last_reinforced_at: now,
      created_at: now,
    },
    {
      id: "unanchored-claim",
      text: "A legacy claim without a current anchor",
      source_ids: ["source-one"],
      confidence_level: "sourced",
      confidence_score: 0.8,
      last_reinforced_at: now,
      created_at: now,
    },
  ],
};

function span(id: string, sourceId: string, text: string, stale = false): SourceSpanResponse {
  return {
    id,
    source_id: sourceId,
    locator_kind: "text-byte-range",
    locator: {},
    text,
    fingerprint: id,
    stale,
    created_at: now,
  };
}

const wrongSpan = span("unrelated", "source-one", "The first paragraph is unrelated.");
const exactSpan = span("actual", "source-one", "The claim's exact supporting paragraph.");
const otherSpan = span("additional", "source-two", "A second supporting paragraph in another source.");
const staleSpan = span("outdated", "source-one", "A stale passage that no longer matches.", true);

const citations: ArticleCitationsResponse = {
  article_id: article.id,
  article_title: article.title,
  // Deliberately reverse the order to check that matching uses claim IDs.
  claims: [
    { ...claims.claims[1], source_spans: [staleSpan] },
    { ...claims.claims[0], source_spans: [exactSpan, otherSpan, staleSpan] },
  ],
};

test("index claim anchors by claim ID and exclude stale or duplicate spans", () => {
  const indexed = indexClaimSpans([
    citations.claims[0],
    { ...citations.claims[1], source_spans: [...citations.claims[1].source_spans, exactSpan] },
  ]);
  expect(indexed.get("anchored-claim")).toEqual([exactSpan, otherSpan]);
  expect(indexed.get("unanchored-claim")).toEqual([]);
  expect(indexed.get("missing-claim")).toBeUndefined();
});

async function mockArticle(page: Page, citationsFail = false) {
  let allSpansRequests = 0;
  await page.route("**/auth/me", (route) => route.fulfill({
    json: { id: "anonymous", name: null, email: "", avatar_url: null },
  }));
  await page.route("**/api/**", (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path === "/api/settings/onboarding-status") return route.fulfill({ json: { completed: true } });
    if (path === "/api/wiki/articles/" + article.slug) return route.fulfill({ json: article });
    if (path === "/api/wiki/articles/" + article.id + "/claims") return route.fulfill({ json: claims });
    if (path === "/api/wiki/articles/" + article.id + "/citations") {
      return citationsFail
        ? route.fulfill({ status: 503, json: { detail: "Unavailable" } })
        : route.fulfill({ json: citations });
    }
    if (path.endsWith("/spans")) {
      // Old behavior would pick the unrelated first paragraph.
      allSpansRequests += 1;
      return route.fulfill({ json: [wrongSpan, exactSpan] });
    }
    return route.fulfill({ json: [] });
  });
  await page.route("**/ingest/sources/source-two/content", (route) => route.fulfill({
    json: { content: "Introduction. " + otherSpan.text },
  }));
  await page.goto("/wiki/" + article.slug);
  await page.getByRole("button", { name: "View claim confidence" }).click();
  return () => allSpansRequests;
}

test("claim previews render each exact anchor, never arbitrary source paragraphs", async ({ page }) => {
  const allSpansRequests = await mockArticle(page);
  await expect(page.getByText("No current anchored citation")).toHaveCount(1);
  await expect(page.getByRole("button", { name: /View claim citation/ })).toHaveCount(2);

  await page.getByRole("button", { name: "View claim citation 1" }).click();
  await expect(page.locator("blockquote")).toHaveText(exactSpan.text);
  await expect(page.getByText(wrongSpan.text)).toHaveCount(0);

  await page.getByRole("button", { name: "View claim citation 2" }).click();
  await expect(page.locator("blockquote")).toHaveText(otherSpan.text);
  await expect(page.getByText("Source two", { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "View in source" }).click();
  await expect(page.getByRole("heading", { name: "Source Preview" })).toBeVisible();
  await expect(page.getByText(otherSpan.text, { exact: true })).toBeVisible();
  expect(allSpansRequests()).toBe(0);
});

test("claim source list is not used as a substitute when citation lookup fails", async ({ page }) => {
  const allSpansRequests = await mockArticle(page, true);
  await expect(page.getByText("Citations unavailable")).toHaveCount(2);
  await expect(page.getByRole("button", { name: /View claim citation/ })).toHaveCount(0);
  await expect(page.getByText(wrongSpan.text)).toHaveCount(0);
  expect(allSpansRequests()).toBe(0);
});
