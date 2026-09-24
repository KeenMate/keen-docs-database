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
    _description := 'public.doc_set/doc_set_package/doc_variant/document/content_blob + ensure/get/resolve/search');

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

-- public.doc_nav — the authored navigation tree of a set, ONE row per node, stored as a
-- materialized path (ext.ltree) so rendering the sidebar is a single ordered select with no
-- recursion at all (the auth.permission / gcp-documenthub category_tree pattern). Precomputed:
--   node_path    : the full path; segments are node codes, e.g. guides.forms
--   sort_key     : zero-padded sibling order joined along the path — the pre-order sequence a
--                  renderer walks, so `order by sort_key` alone yields the drawn tree.
--   has_children : set on the PARENT at write time, so "is this a branch?" is a column read.
--   full_title   : the breadcrumb ("Guides / Forms"), denormalized from the ancestors.
-- A node is either a SECTION (a grouping label, slug null) or a LEAF pointing at a page by
-- slug. slug is version-independent — the harness resolves slug → document in the variant it
-- is rendering — so the same nav serves every version. variant_code optionally pins a leaf
-- to one variant (e.g. a doc-set-wide 'main' page); null means "the active variant".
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
    is_section   boolean   not null default false,
    has_children boolean   not null default false,
    sort_order   integer   not null default 0,
    sort_key     text
);

create unique index if not exists uq_doc_nav      on public.doc_nav (doc_set_id, node_path);
create index        if not exists ix_doc_nav_path on public.doc_nav using gist (node_path);
create index        if not exists ix_doc_nav_set  on public.doc_nav (doc_set_id, sort_key);

-- ---------------------------------------------------------------------------
-- Functions
-- ---------------------------------------------------------------------------

-- internal.markdown_to_search_text — reduce a stored .md page to the readable prose we
-- want in the full-text index: drop everything that is *syntax*, not content, so a query
-- ranks on what the page says, not on `:::showcase`, fence flags or demo code.
--
-- Best-effort, deterministic, dependency-free (pure regex) so the ingestion boundary can
-- derive it without the Elixir engine — the future publish CLI may instead pass the
-- engine's own node-tree extraction via ensure_document(_search_text := …), which wins.
-- Steps, in order: strip leading front matter · `:::code`/`:::demo`/`:::run` blocks (their
-- bodies are source, not prose) · fenced code (``` and ~~~) · remaining `:::`
-- directive lines · angle brackets · table pipes · [label](url) → label · residual md markers
-- (`# * _ > ~ [ ]`) · separator/rule dash-runs · collapse whitespace. Caller lowercases
-- and accent-folds the result.
create or replace function internal.markdown_to_search_text(_md text)
returns text
language sql
immutable
as $$
    select regexp_replace(
           regexp_replace(
           regexp_replace(
           regexp_replace(
           regexp_replace(
           regexp_replace(
           regexp_replace(
           regexp_replace(
           regexp_replace(
           regexp_replace(
           regexp_replace(coalesce(_md, ''), '\A---\s*\n.*?\n---\s*\n', ' ', ''),
                               ':::(?:code|demo|run)[^\n]*\n.*?\n[ \t]*:::[ \t]*(\n|$)', ' ', 'g'), -- code/demo/run blocks
                               '`{3,}[^\n]*\n.*?`{3,}', ' ', 'g'),   -- ``` fences
                               '~{3,}[^\n]*\n.*?~{3,}', ' ', 'g'),   -- ~~~ fences
                               '^\s*:::.*$',            ' ', 'gn'),  -- remaining directive lines
                               '[<>]',                  ' ', 'g'),   -- angle brackets only
                                                                     -- (keep `<web-multiselect>` as a token)
                               '[|]',                   ' ', 'g'),   -- table pipes
                               '\[([^\]]*)\]\([^)]*\)', '\1', 'g'),  -- links -> label
                               '[`#*_>~\[\]]',          ' ', 'g'),   -- md markers
                               '-{2,}',                 ' ', 'g'),   -- --- separators/hr
                               '\s+',                   ' ', 'g');   -- collapse whitespace
$$;

-- internal.document_keywords — normalized front-matter search metadata. `keywords` may be
-- a JSON array (["forms","validation"]) or a plain string; description/summary are folded
-- in so an author's abstract is searchable even when its words never appear in the body.
create or replace function internal.document_keywords(_frontmatter jsonb)
returns text
language sql
immutable
as $$
    select nullif(lower(ext.unaccent(trim(concat_ws(' ',
        _frontmatter->>'description',
        _frontmatter->>'summary',
        case jsonb_typeof(_frontmatter->'keywords')
            when 'array'  then (select string_agg(kw, ' ')
                                from jsonb_array_elements_text(_frontmatter->'keywords') kw)
            when 'string' then _frontmatter->>'keywords'
            else ''
        end
    )))), '');
$$;

-- public.ensure_doc_set — idempotent upsert of a doc set by code. _kind_code null =
-- "leave kind alone" (new sets default to 'component'; existing keep theirs) so
-- re-publishing a page never clobbers a deliberate kind.
create or replace function public.ensure_doc_set(
    _created_by text,
    _correlation_id text,
    _code text,
    _title text default null,
    _kind_code text default null,
    _description text default null,
    _home_slug text default null,
    _settings jsonb default null,
    _tenant_id integer default 1
)
returns table(__doc_set_id integer, __code text, __kind_code text, __title text,
              __description text, __home_slug text, __settings jsonb)
rows 1
language plpgsql
as $$
begin
    -- null-means-leave-alone for every optional field, so a later call that only sets the
    -- title (e.g. ensure_doc_set_package's bootstrap) never wipes an already-seeded homepage
    -- or settings blob.
    return query
        insert into public.doc_set as s
            (code, kind_code, title, description, home_slug, settings, created_by, updated_by)
        values (_code, coalesce(_kind_code, 'component'), _title, _description, _home_slug,
                coalesce(_settings, '{}'::jsonb), _created_by, _created_by)
        on conflict (code) do update
            set kind_code   = coalesce(_kind_code, s.kind_code),
                title       = coalesce(_title, s.title),
                description = coalesce(_description, s.description),
                home_slug   = coalesce(_home_slug, s.home_slug),
                settings    = coalesce(_settings, s.settings),
                updated_by  = _created_by,
                updated_at  = now()
        returning s.doc_set_id, s.code, s.kind_code, s.title,
                  s.description, s.home_slug, s.settings;
end;
$$;

-- public.ensure_doc_set_package — attach (or update) a registry identity to a set,
-- creating the set if needed.
create or replace function public.ensure_doc_set_package(
    _created_by text,
    _correlation_id text,
    _doc_set_code text,
    _ecosystem_code text,
    _package_name text,
    _is_primary boolean default false,
    _tenant_id integer default 1
)
returns table(__doc_set_package_id integer, __doc_set_id integer, __ecosystem_code text, __package_name text)
rows 1
language plpgsql
as $$
declare
    ___doc_set_id integer;
begin
    select eds.__doc_set_id into ___doc_set_id
    from public.ensure_doc_set(_created_by, _correlation_id, _doc_set_code,
                               null, null, null, null, null, _tenant_id) eds;

    return query
        insert into public.doc_set_package as sp
            (doc_set_id, ecosystem_code, package_name, is_primary, created_by, updated_by)
        values (___doc_set_id, _ecosystem_code, _package_name, coalesce(_is_primary, false), _created_by, _created_by)
        on conflict (ecosystem_code, package_name) do update
            set is_primary = coalesce(_is_primary, sp.is_primary),
                updated_by = _created_by,
                updated_at = now()
        returning sp.doc_set_package_id, sp.doc_set_id, sp.ecosystem_code, sp.package_name;
end;
$$;

-- public.ensure_doc_variant — idempotent upsert of a (set, variant), creating the set
-- if needed. All optional attrs are null-means-leave-alone on update.
create or replace function public.ensure_doc_variant(
    _created_by text,
    _correlation_id text,
    _doc_set_code text,
    _code text,
    _title text default null,
    _is_default boolean default null,
    _show_in_path boolean default null,
    _sort_order integer default null,
    _maturity_code text default null,
    _applies_to jsonb default null,
    _content_sha text default null,
    _tenant_id integer default 1
)
returns table(__doc_variant_id integer, __doc_set_id integer, __code text)
rows 1
language plpgsql
as $$
declare
    ___doc_set_id integer;
begin
    select eds.__doc_set_id into ___doc_set_id
    from public.ensure_doc_set(_created_by, _correlation_id, _doc_set_code,
                               null, null, null, null, null, _tenant_id) eds;

    return query
        insert into public.doc_variant as v
            (doc_set_id, code, title, is_default, show_in_path, sort_order,
             maturity_code, applies_to, content_sha, created_by, updated_by)
        values
            (___doc_set_id, _code, _title, coalesce(_is_default, false), coalesce(_show_in_path, true),
             coalesce(_sort_order, 0), _maturity_code, _applies_to, _content_sha, _created_by, _created_by)
        on conflict (doc_set_id, code) do update
            set title         = coalesce(_title, v.title),
                is_default    = coalesce(_is_default, v.is_default),
                show_in_path  = coalesce(_show_in_path, v.show_in_path),
                sort_order    = coalesce(_sort_order, v.sort_order),
                maturity_code = coalesce(_maturity_code, v.maturity_code),
                applies_to    = coalesce(_applies_to, v.applies_to),
                content_sha   = coalesce(_content_sha, v.content_sha),
                updated_by    = _created_by,
                updated_at    = now()
        returning v.doc_variant_id, v.doc_set_id, v.code;
end;
$$;

-- public.ensure_content_blob — content-addressed insert. __deduped = true when the bytes
-- were already present (nothing written) — the P4 dedup, in SQL.
create or replace function public.ensure_content_blob(
    _created_by text,
    _sha text,
    _content bytea,
    _byte_size bigint
)
returns table(__sha text, __deduped boolean)
rows 1
language plpgsql
as $$
declare
    __rows integer;
begin
    insert into public.content_blob (sha, byte_size, content, created_by)
    values (_sha, _byte_size, _content, _created_by)
    on conflict (sha) do nothing;

    get diagnostics __rows = row_count;
    return query select _sha, (__rows = 0);
end;
$$;

-- public.ensure_document — publish one page into a variant: dedup its bytes into a blob,
-- ensure the set + variant, then upsert the document with its derived search projection.
-- The stored blob is the raw .md (front matter + body); the index is built from the
-- readable prose (internal.markdown_to_search_text) + the front-matter keywords, NOT the
-- markdown syntax. `_search_text` lets a smarter caller (the engine's node-tree
-- extraction) override the SQL prose stripper; null = derive it here.
create or replace function public.ensure_document(
    _created_by text,
    _correlation_id text,
    _doc_set_code text,
    _variant_code text,
    _slug text,
    _title text,
    _content text,
    _frontmatter jsonb   default '{}'::jsonb,
    _content_sha text    default null,
    _search_text text    default null,
    _tenant_id integer   default 1
)
returns table(__document_id bigint, __content_sha text, __deduped boolean)
rows 1
language plpgsql
as $$
declare
    ___doc_variant_id integer;
    __bytes           bytea   := convert_to(_content, 'UTF8');
    __sha             text;
    __deduped         boolean;
    __frontmatter     jsonb   := coalesce(_frontmatter, '{}'::jsonb);
    __nrm             text    := lower(ext.unaccent(
                                     coalesce(_search_text, internal.markdown_to_search_text(_content))));
    __keywords        text    := internal.document_keywords(__frontmatter);
begin
    __sha := coalesce(_content_sha, 'sha256:' || encode(sha256(__bytes), 'hex'));

    select ecb.__deduped into __deduped
    from public.ensure_content_blob(_created_by, __sha, __bytes, octet_length(__bytes)) ecb;

    select edv.__doc_variant_id into ___doc_variant_id
    from public.ensure_doc_variant(_created_by, _correlation_id, _doc_set_code, _variant_code,
                                   null, null, null, null, null, null, null, _tenant_id) edv;

    return query
        insert into public.document as d
            (doc_variant_id, slug, title, content_sha, frontmatter,
             nrm_search_data, nrm_keywords, created_by, updated_by)
        values
            (___doc_variant_id, _slug, _title, __sha, __frontmatter,
             __nrm, __keywords, _created_by, _created_by)
        on conflict (doc_variant_id, slug) do update
            set title           = excluded.title,
                content_sha     = excluded.content_sha,
                frontmatter     = excluded.frontmatter,
                nrm_search_data = excluded.nrm_search_data,
                nrm_keywords    = excluded.nrm_keywords,
                updated_by      = _created_by,
                updated_at      = now()
        returning d.document_id, __sha, __deduped;
end;
$$;

-- public.list_doc_sets — every documented subject with its primary package identity.
create or replace function public.list_doc_sets()
returns table(__code text, __kind_code text, __title text, __description text,
              __ecosystem_code text, __package_name text)
language sql
stable
as $$
    select s.code, s.kind_code, s.title, s.description, sp.ecosystem_code, sp.package_name
    from public.doc_set s
        left join lateral (
            select p.ecosystem_code, p.package_name
            from public.doc_set_package p
            where p.doc_set_id = s.doc_set_id
            order by p.is_primary desc, p.doc_set_package_id
            limit 1
        ) sp on true
    order by s.code;
$$;

-- public.get_doc_set — a set's full presentation surface for the page shell: identity plus
-- the home_slug and the settings blob (theme / footer / social / head assets). One row.
create or replace function public.get_doc_set(_doc_set_code text)
returns table(__code text, __kind_code text, __title text, __description text,
              __home_slug text, __settings jsonb,
              __ecosystem_code text, __package_name text)
rows 1
language sql
stable
as $$
    select s.code, s.kind_code, s.title, s.description, s.home_slug, s.settings,
           sp.ecosystem_code, sp.package_name
    from public.doc_set s
        left join lateral (
            select p.ecosystem_code, p.package_name
            from public.doc_set_package p
            where p.doc_set_id = s.doc_set_id
            order by p.is_primary desc, p.doc_set_package_id
            limit 1
        ) sp on true
    where s.code = _doc_set_code;
$$;

-- public.ensure_doc_nav — upsert one navigation node by its materialized path, maintaining
-- the precomputed tree fields so reads never recurse:
--   _node_path is a human path ('guides/forms'); path_to_ltree sanitizes it to guides.forms.
--   full_title and sort_key are derived from the PARENT node (already inserted), so parents
--   must be ensured before children — exactly how an author lists a nav tree top-down.
--   The parent is flagged has_children = true here, so a leaf test is a column read.
create or replace function public.ensure_doc_nav(
    _created_by text,
    _correlation_id text,
    _doc_set_code text,
    _node_path text,
    _label text,
    _slug text default null,
    _sort_order integer default 0,
    _is_section boolean default false,
    _variant_code text default null,
    _tenant_id integer default 1
)
returns table(__doc_nav_id integer, __node_path text, __full_title text, __has_children boolean)
rows 1
language plpgsql
as $$
declare
    __doc_set_id   integer;
    __path         ext.ltree := helpers.path_to_ltree(_node_path);
    __parent       ext.ltree := helpers.ltree_parent(__path);
    __has_parent   boolean   := ext.nlevel(__path) > 1;
    __parent_title text;
    __parent_sort  text;
begin
    select s.doc_set_id into __doc_set_id from public.doc_set s where s.code = _doc_set_code;
    if __doc_set_id is null then
        raise exception 'ensure_doc_nav: unknown doc_set %', _doc_set_code;
    end if;

    if __has_parent then
        select n.full_title, n.sort_key into __parent_title, __parent_sort
        from public.doc_nav n
        where n.doc_set_id = __doc_set_id and n.node_path = __parent;
    end if;

    return query
        insert into public.doc_nav as n
            (doc_set_id, node_path, label, slug, variant_code, is_section, sort_order,
             full_title, sort_key, created_by, updated_by)
        values
            (__doc_set_id, __path, _label, _slug, _variant_code, _is_section, _sort_order,
             nullif(concat_ws(' / ', __parent_title, _label), ''),
             concat(coalesce(__parent_sort, ''), lpad(_sort_order::text, 4, '0'), '.'),
             _created_by, _created_by)
        on conflict (doc_set_id, node_path) do update
            set label        = _label,
                slug         = _slug,
                variant_code = _variant_code,
                is_section   = _is_section,
                sort_order   = _sort_order,
                full_title   = nullif(concat_ws(' / ', __parent_title, _label), ''),
                sort_key     = concat(coalesce(__parent_sort, ''), lpad(_sort_order::text, 4, '0'), '.'),
                updated_by   = _created_by,
                updated_at   = now()
        returning n.doc_nav_id, n.node_path::text, n.full_title, n.has_children;

    -- precompute the parent's branch flag (no-op for a root node)
    if __has_parent then
        update public.doc_nav p
        set has_children = true, updated_at = now(), updated_by = _created_by
        where p.doc_set_id = __doc_set_id and p.node_path = __parent and p.has_children = false;
    end if;
end;
$$;

-- public.get_doc_nav — a set's navigation, already flattened into render order. `order by
-- sort_key` alone reproduces the drawn tree (pre-order, siblings by sort_order); `level` is
-- the indent depth. No recursive CTE — the tree was materialized at write time.
create or replace function public.get_doc_nav(_doc_set_code text)
returns table(
    __level integer, __node_path text, __label text, __full_title text,
    __slug text, __variant_code text, __is_section boolean, __has_children boolean
)
language sql
stable
as $$
    select ext.nlevel(n.node_path)::integer, n.node_path::text, n.label, n.full_title,
           n.slug, n.variant_code, n.is_section, n.has_children
    from public.doc_nav n
        inner join public.doc_set s on s.doc_set_id = n.doc_set_id
    where s.code = _doc_set_code
    order by n.sort_key;
$$;

-- public.list_doc_variants — a set's variants, most prominent first. show_in_path tells
-- the renderer whether to include the variant as a URL segment.
create or replace function public.list_doc_variants(_doc_set_code text)
returns table(
    __code text, __title text, __is_default boolean,
    __show_in_path boolean, __maturity_code text, __applies_to jsonb
)
language sql
stable
as $$
    select v.code, v.title, v.is_default, v.show_in_path, v.maturity_code, v.applies_to
    from public.doc_variant v
        inner join public.doc_set s on s.doc_set_id = v.doc_set_id
    where s.code = _doc_set_code
    order by v.sort_order desc, v.code;
$$;

-- public.get_default_variant — the landing variant for a set (is_default, else highest
-- sort_order).
create or replace function public.get_default_variant(_doc_set_code text)
returns table(__code text, __title text, __show_in_path boolean)
rows 1
language sql
stable
as $$
    select v.code, v.title, v.show_in_path
    from public.doc_variant v
        inner join public.doc_set s on s.doc_set_id = v.doc_set_id
    where s.code = _doc_set_code
    order by v.is_default desc, v.sort_order desc, v.code
    limit 1;
$$;

-- public.get_document — fetch a page's rendered inputs (content as text + frontmatter).
-- Public content utility: no permission check.
create or replace function public.get_document(_doc_set_code text, _variant_code text, _slug text)
returns table(__slug text, __title text, __content text, __frontmatter jsonb)
rows 1
language plpgsql
stable
as $$
begin
    return query
        select d.slug, d.title, convert_from(b.content, 'UTF8'), d.frontmatter
        from public.document d
            inner join public.doc_variant v  on v.doc_variant_id = d.doc_variant_id
            inner join public.doc_set s      on s.doc_set_id = v.doc_set_id
            inner join public.content_blob b on b.sha = d.content_sha
        where s.code = _doc_set_code
          and v.code = _variant_code
          and d.slug = _slug;
end;
$$;

-- public.get_document_index — the DERIVED search projection of a page, for inspecting how
-- a document is indexed (the harness renders this next to the page). Returns the extracted
-- prose, the front-matter keywords, and the stored lexemes with their A/B/C weight labels.
create or replace function public.get_document_index(_doc_set_code text, _variant_code text, _slug text)
returns table(__title text, __keywords text, __search_text text, __lexemes text)
rows 1
language plpgsql
stable
as $$
begin
    return query
        select d.title, d.nrm_keywords, d.nrm_search_data, d.search_vector::text
        from public.document d
            inner join public.doc_variant v on v.doc_variant_id = d.doc_variant_id
            inner join public.doc_set s     on s.doc_set_id = v.doc_set_id
        where s.code = _doc_set_code
          and v.code = _variant_code
          and d.slug = _slug;
end;
$$;

-- public.resolve_doc_variant — given an installed package version, find the variant whose
-- declared applies_to covers it (half-open [from, to) semver bounds; pre-release suffix
-- ignored for containment). __matched = false = no coverage, fell back to the default.
create or replace function public.resolve_doc_variant(_doc_set_code text, _version text)
returns table(__code text, __title text, __show_in_path boolean, __matched boolean)
rows 1
language plpgsql
stable
as $$
declare
    __core int[] := string_to_array(split_part(_version, '-', 1), '.')::int[];
    __hit  record;
begin
    select v.code, v.title, v.show_in_path
    into __hit
    from public.doc_variant v
        inner join public.doc_set s on s.doc_set_id = v.doc_set_id
    where s.code = _doc_set_code
      and v.applies_to is not null
      and exists (
            select 1
            from jsonb_array_elements(v.applies_to) r
            where __core >= string_to_array(r->>'from', '.')::int[]
              and __core <  string_to_array(r->>'to',   '.')::int[]
          )
    order by v.sort_order desc
    limit 1;

    if found then
        return query select __hit.code, __hit.title, __hit.show_in_path, true;
    else
        return query select dv.__code, dv.__title, dv.__show_in_path, false
                     from public.get_default_variant(_doc_set_code) dv;
    end if;
end;
$$;

-- public.search_documents — full-text (tsvector, ranked) + trigram substring search.
--   _search_criteria : {"text": "...", "doc_set": "web-multiselect", "kind": "component"}  (WHAT)
--   _search_settings : {"page": 1, "page_size": 20,
--                       "order_by": "rank|title|slug", "order_dir": "desc|asc"}  (HOW)
-- Unknown keys ignored; missing keys defaulted; order_by is whitelisted (no dynamic
-- SQL). tsvector/tsquery stay internal — only stock types cross the boundary.
create or replace function public.search_documents(
    _correlation_id text,
    _search_criteria jsonb   default '{}'::jsonb,
    _search_settings jsonb   default '{}'::jsonb,
    _tenant_id integer       default 1
)
returns table(
    __doc_set_code text,
    __kind_code    text,
    __variant_code text,
    __slug         text,
    __title        text,
    __rank         real,
    __total_count  bigint
)
language plpgsql
stable
as $$
declare
    __text      text    := nullif(_search_criteria->>'text', '');
    __doc_set   text    := nullif(_search_criteria->>'doc_set', '');
    __kind      text    := nullif(_search_criteria->>'kind', '');
    __page      integer := greatest(coalesce((_search_settings->>'page')::int, 1), 1);
    __page_size integer := least(greatest(coalesce((_search_settings->>'page_size')::int, 20), 1), 200);
    __order_by  text    := coalesce(_search_settings->>'order_by', 'rank');
    __order_dir text    := case lower(coalesce(_search_settings->>'order_dir', 'desc'))
                                when 'asc' then 'asc' else 'desc' end;
    __query     tsquery := case when __text is null then null
                                else websearch_to_tsquery('simple', __text) end;
    __nrm       text    := case when __text is null then null
                                else lower(ext.unaccent(__text)) end;
begin
    return query
        with matched as (
            select
                s.code      as doc_set_code,
                s.kind_code as kind_code,
                v.code      as variant_code,
                d.slug      as slug,
                d.title     as title,
                case when __query is null then 0::real
                     else ts_rank(d.search_vector, __query) end as rank
            from public.document d
                inner join public.doc_variant v on v.doc_variant_id = d.doc_variant_id
                inner join public.doc_set s     on s.doc_set_id = v.doc_set_id
            where (__doc_set is null or s.code = __doc_set)
              and (__kind is null or s.kind_code = __kind)
              and (
                    __query is null
                    or d.search_vector @@ __query
                    or d.nrm_search_data like '%' || __nrm || '%'
                    or d.nrm_keywords like '%' || __nrm || '%'
                  )
        )
        select m.doc_set_code, m.kind_code, m.variant_code, m.slug, m.title, m.rank,
               count(*) over () as total_count
        from matched m
        order by
            case when __order_by = 'rank'  and __order_dir = 'desc' then m.rank  end desc nulls last,
            case when __order_by = 'rank'  and __order_dir = 'asc'  then m.rank  end asc  nulls last,
            case when __order_by = 'title' and __order_dir = 'desc' then m.title end desc,
            case when __order_by = 'title' and __order_dir = 'asc'  then m.title end asc,
            m.slug
        limit __page_size offset (__page - 1) * __page_size;
end;
$$;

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

-- ---- functions -----------------------------------------------------------

create or replace function public.ensure_site(
    _created_by text, _correlation_id text, _code text,
    _title text default null, _description text default null,
    _home_slug text default null, _settings jsonb default null,
    _tenant_id integer default 1
)
returns table(__site_id integer, __code text, __title text, __description text,
              __home_slug text, __settings jsonb)
rows 1
language plpgsql
as $$
begin
    return query
        insert into public.site as s
            (code, title, description, home_slug, settings, created_by, updated_by)
        values (_code, _title, _description, _home_slug,
                coalesce(_settings, '{}'::jsonb), _created_by, _created_by)
        on conflict (code) do update
            set title       = coalesce(_title, s.title),
                description = coalesce(_description, s.description),
                home_slug   = coalesce(_home_slug, s.home_slug),
                settings    = coalesce(_settings, s.settings),
                updated_by  = _created_by,
                updated_at  = now()
        returning s.site_id, s.code, s.title, s.description, s.home_slug, s.settings;
end;
$$;

create or replace function public.get_site(_code text)
returns table(__code text, __title text, __description text, __home_slug text, __settings jsonb)
rows 1
language sql
stable
as $$
    select s.code, s.title, s.description, s.home_slug, s.settings
    from public.site s
    where s.code = _code;
$$;

-- ensure_site_page — publish a global page (mirrors ensure_document, without a variant).
create or replace function public.ensure_site_page(
    _created_by text, _correlation_id text, _site_code text,
    _slug text, _title text, _content text,
    _frontmatter jsonb default '{}'::jsonb, _content_sha text default null,
    _search_text text default null, _tenant_id integer default 1
)
returns table(__site_page_id bigint, __content_sha text, __deduped boolean)
rows 1
language plpgsql
as $$
declare
    __site_id     integer;
    __bytes       bytea := convert_to(_content, 'UTF8');
    __sha         text;
    __deduped     boolean;
    __frontmatter jsonb := coalesce(_frontmatter, '{}'::jsonb);
    __nrm         text  := lower(ext.unaccent(
                              coalesce(_search_text, internal.markdown_to_search_text(_content))));
    __keywords    text  := internal.document_keywords(__frontmatter);
begin
    select s.site_id into __site_id from public.site s where s.code = _site_code;
    if __site_id is null then
        raise exception 'ensure_site_page: unknown site %', _site_code;
    end if;

    __sha := coalesce(_content_sha, 'sha256:' || encode(sha256(__bytes), 'hex'));

    select ecb.__deduped into __deduped
    from public.ensure_content_blob(_created_by, __sha, __bytes, octet_length(__bytes)) ecb;

    return query
        insert into public.site_page as p
            (site_id, slug, title, content_sha, frontmatter,
             nrm_search_data, nrm_keywords, created_by, updated_by)
        values
            (__site_id, _slug, _title, __sha, __frontmatter,
             __nrm, __keywords, _created_by, _created_by)
        on conflict (site_id, slug) do update
            set title           = excluded.title,
                content_sha     = excluded.content_sha,
                frontmatter     = excluded.frontmatter,
                nrm_search_data = excluded.nrm_search_data,
                nrm_keywords    = excluded.nrm_keywords,
                updated_by      = _created_by,
                updated_at      = now()
        returning p.site_page_id, __sha, __deduped;
end;
$$;

create or replace function public.get_site_page(_site_code text, _slug text)
returns table(__slug text, __title text, __content text, __frontmatter jsonb)
rows 1
language plpgsql
stable
as $$
begin
    return query
        select p.slug, p.title, convert_from(b.content, 'UTF8'), p.frontmatter
        from public.site_page p
            inner join public.site s         on s.site_id = p.site_id
            inner join public.content_blob b on b.sha = p.content_sha
        where s.code = _site_code and p.slug = _slug;
end;
$$;

-- ensure_site_nav — upsert a hub nav node (mirrors ensure_doc_nav). A leaf targets a
-- site_page (_slug), a doc_set (_doc_set_code) or an external URL (_url).
create or replace function public.ensure_site_nav(
    _created_by text, _correlation_id text, _site_code text,
    _node_path text, _label text,
    _slug text default null, _doc_set_code text default null, _url text default null,
    _sort_order integer default 0, _is_section boolean default false,
    _tenant_id integer default 1
)
returns table(__site_nav_id integer, __node_path text, __full_title text, __has_children boolean)
rows 1
language plpgsql
as $$
declare
    __site_id      integer;
    __path         ext.ltree := helpers.path_to_ltree(_node_path);
    __parent       ext.ltree := helpers.ltree_parent(__path);
    __has_parent   boolean   := ext.nlevel(__path) > 1;
    __parent_title text;
    __parent_sort  text;
begin
    select s.site_id into __site_id from public.site s where s.code = _site_code;
    if __site_id is null then
        raise exception 'ensure_site_nav: unknown site %', _site_code;
    end if;

    if __has_parent then
        select n.full_title, n.sort_key into __parent_title, __parent_sort
        from public.site_nav n
        where n.site_id = __site_id and n.node_path = __parent;
    end if;

    return query
        insert into public.site_nav as n
            (site_id, node_path, label, slug, doc_set_code, url, is_section, sort_order,
             full_title, sort_key, created_by, updated_by)
        values
            (__site_id, __path, _label, _slug, _doc_set_code, _url, _is_section, _sort_order,
             nullif(concat_ws(' / ', __parent_title, _label), ''),
             concat(coalesce(__parent_sort, ''), lpad(_sort_order::text, 4, '0'), '.'),
             _created_by, _created_by)
        on conflict (site_id, node_path) do update
            set label        = _label,
                slug         = _slug,
                doc_set_code = _doc_set_code,
                url          = _url,
                is_section   = _is_section,
                sort_order   = _sort_order,
                full_title   = nullif(concat_ws(' / ', __parent_title, _label), ''),
                sort_key     = concat(coalesce(__parent_sort, ''), lpad(_sort_order::text, 4, '0'), '.'),
                updated_by   = _created_by,
                updated_at   = now()
        returning n.site_nav_id, n.node_path::text, n.full_title, n.has_children;

    if __has_parent then
        update public.site_nav p
        set has_children = true, updated_at = now(), updated_by = _created_by
        where p.site_id = __site_id and p.node_path = __parent and p.has_children = false;
    end if;
end;
$$;

create or replace function public.get_site_nav(_site_code text)
returns table(
    __level integer, __node_path text, __label text, __full_title text,
    __slug text, __doc_set_code text, __url text, __is_section boolean, __has_children boolean,
    __sort_order integer
)
language sql
stable
as $$
    -- sort_order is projected, not just ordered by: the renderer feeds it to the header's
    -- fit engine as each item's collapse priority, so the editorial order that decides WHERE
    -- an item sits also decides WHICH item yields first when the bar runs out of room.
    select ext.nlevel(n.node_path)::integer, n.node_path::text, n.label, n.full_title,
           n.slug, n.doc_set_code, n.url, n.is_section, n.has_children,
           n.sort_order
    from public.site_nav n
        inner join public.site s on s.site_id = n.site_id
    where s.code = _site_code
    order by n.sort_key;
$$;

select * from public.stop_version_update('1', _component := 'keen_docs');
