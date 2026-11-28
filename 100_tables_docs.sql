/*
 * keen-docs content domain
 * =========================
 *
 * A `doc_set` is any documented subject — a component library (web-multiselect), a
 * guidelines collection, an infrastructure area — discriminated by `kind_code`. Under
 * each set sits one or more `doc_variant`s: a NEUTRAL partition whose meaning follows
 * the set's kind —
 *     component      -> a VERSION   ('2.0.0'; carries applies_to + maturity)
 *     infrastructure -> a DIVISION  ('azure' / 'aws'; parallel, unordered)
 *     guide          -> a single default variant ('main'; show_in_path = false, so its
 *                       URL segment is omitted -> generic guides carry no version)
 * Documents (pages) hang off a variant; their bytes live once in a content-addressed
 * `content_blob`. Component sets also declare their package identity (npm/nuget/hex/…)
 * in `doc_set_package`, so an uploaded package.json/csproj/mix.exs resolves to the
 * right doc version via `applies_to`.
 *
 * Tables and their public API live in the `public` schema (main project tables go in
 * public); const lookups go in `const`. The 000-099 range is the borrowed
 * permission-model framework, so this app domain starts at 100.
 *
 * Layering note: reads/search/resolve are public content utilities (docs are public) so
 * they carry no permission check. Publishing (ensure_*) is a mutation that will move
 * behind an auth.* permission check + public.journal audit once API-key auth is wired.
 *
 * Component: keen_docs
 */

set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;

select *
from public.start_version_update('1',
    'keen-docs content domain',
    _component := 'keen_docs',
    _description := 'public.doc_set/doc_set_package/doc_variant/document/content_blob/doc_asset/doc_nav + ensure/delete/get/list/resolve/search');

-- ---------------------------------------------------------------------------
-- Lookups (const) — FK, not enum/CHECK, so new values are data not migrations
-- ---------------------------------------------------------------------------

-- What a doc_set *is* — drives rendering/routing.
create table if not exists const.doc_set_kind (
    code  text not null primary key,
    title text not null
);

insert into const.doc_set_kind (code, title) values
    ('component',      'Component library'),
    ('guide',          'Guide / guidelines'),
    ('infrastructure', 'Infrastructure documentation')
on conflict (code) do nothing;

-- How a documented thing is distributed — drives package detection, install snippets
-- and registry links. `manifest_file` is the file we parse from an uploaded project;
-- null (executable) = no manifest, so those sets get a manual version picker.
create table if not exists const.package_ecosystem (
    code                  text not null primary key,
    title                 text not null,
    manifest_file         text,
    install_template      text,
    registry_url_template text
);

insert into const.package_ecosystem (code, title, manifest_file, install_template, registry_url_template) values
    ('npm',       'Node.js / npm',   'package.json', 'npm install {name}@{version}',            'https://www.npmjs.com/package/{name}'),
    ('nuget',     'NuGet',           '*.csproj',     'dotnet add package {name} --version {version}', 'https://www.nuget.org/packages/{name}'),
    ('hex',       'Elixir / Hex',    'mix.exs',      '{:{name}, "~> {version}"}',                'https://hex.pm/packages/{name}'),
    ('go_module', 'Go module',       'go.mod',       'go get {name}@v{version}',                 'https://pkg.go.dev/{name}'),
    ('cargo',     'Rust / Cargo',    'Cargo.toml',   'cargo add {name}@{version}',               'https://crates.io/crates/{name}'),
    ('executable','Executable / CLI', null,           null,                                       null)
on conflict (code) do nothing;

-- Release maturity of a version-variant — `latest` picks the highest stable, so a
-- pre-release (rc/beta/alpha) is reachable but never the default.
create table if not exists const.version_maturity (
    code      text    not null primary key,
    title     text    not null,
    is_stable boolean not null default false
);

insert into const.version_maturity (code, title, is_stable) values
    ('stable',  'Stable',            true),
    ('rc',      'Release candidate', false),
    ('beta',    'Beta',              false),
    ('alpha',   'Alpha',             false),
    ('nightly', 'Nightly',           false)
on conflict (code) do nothing;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

-- A documented subject. `code` is the URL slug (explicit + stable, independent of any
-- registry name); `kind_code` decides how its variants are interpreted.
-- A documented subject. Beyond identity (code/kind/title) a set carries its whole
-- presentation surface — the keen-docs equivalent of one mkdocs.yml:
--   description : the set's tagline (site_description) — indexed, shown on hub cards.
--   home_slug   : the landing page (mkdocs `Home: index.md`); when set, /:set renders this
--                 document instead of the auto-generated variant list.
--   settings    : the rest of the chrome as one blob (mirrors mkdocs.yml's single file) —
--                 { author, site_url, theme:{accent,logo,favicon}, footer:{copyright,links},
--                   social:[…], head_assets:[…], generator:bool }.
-- The authored navigation tree lives in public.doc_nav (one row per node), not here.
create table if not exists public.doc_set (
    created_at  timestamp with time zone default now()           not null,
    created_by  text                     default 'unknown'::text not null,
    updated_at  timestamp with time zone default now()           not null,
    updated_by  text                     default 'unknown'::text not null,
    doc_set_id  integer generated always as identity primary key,
    code        text not null,
    kind_code   text not null default 'component' references const.doc_set_kind,
    title       text,
    description text,
    home_slug   text,
    settings    jsonb not null default '{}'::jsonb
);

create unique index if not exists uq_doc_set_code on public.doc_set (code);

-- Package identity of a set (0..n): the same subject may ship to several registries, or
-- none (guides/infra). `package_name` is the registry id (@keenmate/web-multiselect,
-- KeenMate.X, github.com/keenmate/…). A registry package maps to exactly one set.
create table if not exists public.doc_set_package (
    created_at         timestamp with time zone default now()           not null,
    created_by         text                     default 'unknown'::text not null,
    updated_at         timestamp with time zone default now()           not null,
    updated_by         text                     default 'unknown'::text not null,
    doc_set_package_id integer generated always as identity primary key,
    doc_set_id         integer not null references public.doc_set,
    ecosystem_code     text    not null references const.package_ecosystem,
    package_name       text    not null,
    is_primary         boolean not null default false
);

create unique index if not exists uq_doc_set_package on public.doc_set_package (ecosystem_code, package_name);
create index        if not exists ix_doc_set_package_set on public.doc_set_package (doc_set_id);

-- A neutral partition of a set. For a component it's a version (applies_to + maturity);
-- for infrastructure a division (azure/aws); for a guide the single 'main' variant with
-- show_in_path = false (its URL segment is omitted). `content_sha` is the whole-variant
-- hash from the publish CLI (dedup key at variant granularity).
create table if not exists public.doc_variant (
    created_at    timestamp with time zone default now()           not null,
    created_by    text                     default 'unknown'::text not null,
    updated_at    timestamp with time zone default now()           not null,
    updated_by    text                     default 'unknown'::text not null,
    doc_variant_id integer generated always as identity primary key,
    doc_set_id     integer not null references public.doc_set,
    code           text    not null,
    title          text,
    is_default     boolean not null default false,
    show_in_path   boolean not null default true,
    sort_order     integer not null default 0,
    maturity_code  text    references const.version_maturity,
    applies_to     jsonb,
    content_sha    text
);

create unique index if not exists uq_doc_variant on public.doc_variant (doc_set_id, code);
-- At most one default variant per set; ensure_doc_variant clears the others before it sets one.
create unique index if not exists uq_doc_variant_default on public.doc_variant (doc_set_id) where is_default;

-- Content-addressed blob store: a file's bytes are stored once per sha, deduped across
-- every variant and set that contains them. Immutable, so no updated_* columns.
create table if not exists public.content_blob (
    created_at timestamp with time zone default now()           not null,
    created_by text                     default 'unknown'::text not null,
    sha        text   not null primary key,
    byte_size  bigint not null,
    content    bytea  not null
);

-- A single page. Its bytes live in content_blob (by sha, the raw .md incl. front matter);
-- the search columns are the DERIVED, indexable projection of that page:
--   nrm_search_data : the page's readable PROSE — markdown/directive/code chrome stripped
--                     (internal.markdown_to_search_text), lowercased + accent-folded.
--   nrm_keywords    : front-matter search metadata (description / summary / keywords),
--                     same normalization — the author's hand-picked terms.
-- search_vector weights them so a title hit outranks a keyword hit outranks a body hit
-- (A > B > C); ts_rank reads those weights. Both nrm_* columns feed the trigram fallback.
create table if not exists public.document (
    created_at timestamp with time zone default now()           not null,
    created_by text                     default 'unknown'::text not null,
    updated_at timestamp with time zone default now()           not null,
    updated_by text                     default 'unknown'::text not null,
    document_id     bigint  generated always as identity primary key,
    doc_variant_id  integer not null references public.doc_variant,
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

create unique index if not exists uq_document        on public.document (doc_variant_id, slug);
create index        if not exists ix_document_search on public.document using gin (search_vector);
create index        if not exists ix_trgm_document_search
    on public.document using gist (nrm_search_data ext.gist_trgm_ops);

-- A file shipped in a content bundle's assets/ folder: an image, demo data, a helper JS module,
-- the component's custom-elements.json. Scoped to a variant, or to the whole set when
-- doc_variant_id is null. `path` is relative to that assets/ folder ('samples.js', 'img/logo.svg').
-- The bytes live in content_blob, so an asset shared by several variants is stored once. The
-- content type is NOT stored: the server derives it from the extension against a fixed whitelist.
create table if not exists public.doc_asset (
    created_at     timestamp with time zone default now()           not null,
    created_by     text                     default 'unknown'::text not null,
    updated_at     timestamp with time zone default now()           not null,
    updated_by     text                     default 'unknown'::text not null,
    doc_asset_id   bigint  generated always as identity primary key,
    doc_set_id     integer not null references public.doc_set,
    doc_variant_id integer references public.doc_variant,
    path           text    not null,
    content_sha    text    not null references public.content_blob
);

create unique index if not exists uq_doc_asset on public.doc_asset (doc_set_id, doc_variant_id, path) nulls not distinct;

-- public.doc_nav — the authored navigation tree of a set, ONE row per node, stored as a
-- materialized path (ext.ltree) so rendering the sidebar is a single ordered select with no
-- recursion at all (the auth.permission / gcp-documenthub category_tree pattern). Precomputed:
--   node_path    : the full path; segments are node codes, e.g. guides.forms
--   sort_key     : zero-padded sibling order joined along the path — the pre-order sequence a
--                  renderer walks, so `order by sort_key` alone yields the drawn tree.
--   has_children : set on the PARENT at write time, so "is this a branch?" is a column read.
--   full_title   : the breadcrumb ("Guides / Forms"), denormalized from the ancestors.
-- A node is either a SECTION (a grouping label, slug null) or a LEAF pointing at a page by
-- slug, or an external link by url (never both). slug is version-independent — the harness
-- resolves slug → document in the variant it is rendering — so the same nav serves every
-- version. variant_code optionally pins a leaf to one variant (e.g. a doc-set-wide 'shared'
-- page); null means "the active variant". url is http(s) or site-relative only, so a
-- javascript: / data: link can't get in even if the ingest's own check is bypassed.
create table if not exists public.doc_nav (
    created_at   timestamp with time zone default now()           not null,
    created_by   text                     default 'unknown'::text not null,
    updated_at   timestamp with time zone default now()           not null,
    updated_by   text                     default 'unknown'::text not null,
    doc_nav_id   integer   generated always as identity primary key,
    doc_set_id   integer   not null references public.doc_set,
    node_path    ext.ltree not null,
    label        text      not null,
    full_title   text,
    slug         text,
    variant_code text,
    url          text,
    is_section   boolean   not null default false,
    has_children boolean   not null default false,
    sort_order   integer   not null default 0,
    sort_key     text,
    constraint ck_doc_nav_target check (
        case when is_section then num_nonnulls(slug, url) = 0 else num_nonnulls(slug, url) = 1 end),
    constraint ck_doc_nav_url check (url is null or url ~* '^(https?://|/)')
);

create unique index if not exists uq_doc_nav      on public.doc_nav (doc_set_id, node_path);
create index        if not exists ix_doc_nav_path on public.doc_nav using gist (node_path);
create index        if not exists ix_doc_nav_set  on public.doc_nav (doc_set_id, sort_key);

select * from public.stop_version_update('1', _component := 'keen_docs');
