/*
 * keen-docs hub — tables
 * ======================
 *
 * public.site / site_page / site_nav — the aggregating hub (docs.keenmate.dev).
 *
 * Component: keen_docs
 */

set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;

-- ===========================================================================
-- Global (hub) domain — the site that AGGREGATES the doc_sets (docs.keenmate.dev): its own
-- landing, standalone global pages, and a cross-set navigation. Kept as its OWN tables
-- (site / site_page / site_nav), parallel to doc_set / document / doc_nav, so "the hub" is
-- explicit rather than a reserved magic doc_set code.
-- ===========================================================================

-- public.site — a top-level site. Normally one row ('hub'); `code` keys it so a second
-- aggregate is possible. Same presentation surface as a doc_set (home_slug + settings blob).
create table if not exists public.site (
    created_at  timestamp with time zone default now()           not null,
    created_by  text                     default 'unknown'::text not null,
    updated_at  timestamp with time zone default now()           not null,
    updated_by  text                     default 'unknown'::text not null,
    site_id     integer generated always as identity primary key,
    code        text not null,
    title       text,
    description text,
    home_slug   text,
    settings    jsonb not null default '{}'::jsonb
);
create unique index if not exists uq_site_code on public.site (code);

-- public.site_page — a global standalone page (About, Contributing, a cross-library guide),
-- not tied to any doc_set. Parallels public.document: bytes in content_blob, the same derived
-- weighted search projection.
create table if not exists public.site_page (
    created_at      timestamp with time zone default now()           not null,
    created_by      text                     default 'unknown'::text not null,
    updated_at      timestamp with time zone default now()           not null,
    updated_by      text                     default 'unknown'::text not null,
    site_page_id    bigint  generated always as identity primary key,
    site_id         integer not null references public.site,
    slug            text    not null,
    title           text,
    content_sha     text    not null references public.content_blob,
    frontmatter     jsonb   default '{}'::jsonb not null,
    nrm_search_data text,
    nrm_keywords    text,
    search_vector   tsvector generated always as (
        setweight(to_tsvector('simple', coalesce(title, '')),           'A') ||
        setweight(to_tsvector('simple', coalesce(nrm_keywords, '')),    'B') ||
        setweight(to_tsvector('simple', coalesce(nrm_search_data, '')), 'C')
    ) stored
);
create unique index if not exists uq_site_page        on public.site_page (site_id, slug);
create index        if not exists ix_site_page_search on public.site_page using gin (search_vector);
create index        if not exists ix_trgm_site_page   on public.site_page using gist (nrm_search_data ext.gist_trgm_ops);

-- public.site_nav — the hub's top-level navigation, a materialized-path tree like doc_nav.
-- A leaf targets exactly one of: an internal site_page (slug), a whole doc_set (doc_set_code →
-- its homepage), or an external URL — that union IS the cross-set navigation.
create table if not exists public.site_nav (
    created_at   timestamp with time zone default now()           not null,
    created_by   text                     default 'unknown'::text not null,
    updated_at   timestamp with time zone default now()           not null,
    updated_by   text                     default 'unknown'::text not null,
    site_nav_id  integer   generated always as identity primary key,
    site_id      integer   not null references public.site,
    node_path    ext.ltree not null,
    label        text      not null,
    full_title   text,
    slug         text,
    doc_set_code text,
    url          text,
    is_section   boolean   not null default false,
    has_children boolean   not null default false,
    sort_order   integer   not null default 0,
    sort_key     text
);
create unique index if not exists uq_site_nav      on public.site_nav (site_id, node_path);
create index        if not exists ix_site_nav_path on public.site_nav using gist (node_path);
create index        if not exists ix_site_nav_site on public.site_nav (site_id, sort_key);
