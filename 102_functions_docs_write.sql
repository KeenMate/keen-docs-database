/*
 * keen-docs content — write functions
 * ===================================
 *
 * Idempotent upserts (ensure_*) the publish/ingest path calls. Will move behind an auth.*
 * permission check + public.journal audit once API-key auth is wired.
 *
 * Functions:
 * - public.ensure_doc_set
 * - public.ensure_doc_set_package
 * - public.ensure_doc_variant
 * - public.ensure_content_blob
 * - public.ensure_document
 * - public.ensure_doc_nav
 *
 * Component: keen_docs
 */

set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;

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
