/*
 * keen-docs content — read functions
 * ==================================
 *
 * Public content utilities (docs are public): no permission check.
 *
 * Functions:
 * - public.list_doc_sets
 * - public.get_doc_set
 * - public.get_doc_nav
 * - public.list_doc_variants
 * - public.get_default_variant
 * - public.get_document
 * - public.get_document_index
 * - public.list_documents
 * - public.list_doc_assets
 * - public.get_doc_asset
 * - public.resolve_doc_variant
 * - public.search_documents
 *
 * Component: keen_docs
 */

set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;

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

-- public.get_doc_nav — a set's navigation, already flattened into render order. `order by
-- sort_key` alone reproduces the drawn tree (pre-order, siblings by sort_order); `level` is
-- the indent depth. No recursive CTE — the tree was materialized at write time.
create or replace function public.get_doc_nav(_doc_set_code text)
returns table(
    __level integer, __node_path text, __label text, __full_title text,
    __slug text, __variant_code text, __url text, __is_section boolean, __has_children boolean
)
language sql
stable
as $$
    select ext.nlevel(n.node_path)::integer, n.node_path::text, n.label, n.full_title,
           n.slug, n.variant_code, n.url, n.is_section, n.has_children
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

-- public.list_documents — a variant's pages with their content hashes, by slug. Ingest diffs
-- this against a bundle: an unchanged sha needs no write, a slug the bundle lacks is pruned.
create or replace function public.list_documents(_doc_set_code text, _variant_code text)
returns table(__slug text, __title text, __content_sha text)
language sql
stable
as $$
    select d.slug, d.title, d.content_sha
    from public.document d
        inner join public.doc_variant v on v.doc_variant_id = d.doc_variant_id
        inner join public.doc_set s     on s.doc_set_id = v.doc_set_id
    where s.code = _doc_set_code
      and v.code = _variant_code
    order by d.slug;
$$;

-- public.list_doc_assets — a variant's assets (or the set-wide ones when _variant_code is
-- null) with their content hashes, by path. Same role as list_documents for ingest.
create or replace function public.list_doc_assets(_doc_set_code text, _variant_code text)
returns table(__path text, __content_sha text, __byte_size bigint)
language sql
stable
as $$
    select a.path, a.content_sha, b.byte_size
    from public.doc_asset a
        inner join public.doc_set s      on s.doc_set_id = a.doc_set_id
        inner join public.content_blob b on b.sha = a.content_sha
        left join public.doc_variant v   on v.doc_variant_id = a.doc_variant_id
    where s.code = _doc_set_code
      and v.code is not distinct from _variant_code
    order by a.path;
$$;

-- public.get_doc_asset — one asset's bytes, for the /_assets/ routes. _variant_code null =
-- a set-wide asset. The caller derives the content type from the path's extension.
create or replace function public.get_doc_asset(_doc_set_code text, _variant_code text, _path text)
returns table(__path text, __content bytea, __content_sha text, __byte_size bigint)
rows 1
language sql
stable
as $$
    select a.path, b.content, a.content_sha, b.byte_size
    from public.doc_asset a
        inner join public.doc_set s      on s.doc_set_id = a.doc_set_id
        inner join public.content_blob b on b.sha = a.content_sha
        left join public.doc_variant v   on v.doc_variant_id = a.doc_variant_id
    where s.code = _doc_set_code
      and v.code is not distinct from _variant_code
      and a.path = _path;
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
