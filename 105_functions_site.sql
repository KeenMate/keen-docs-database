/*
 * keen-docs hub — functions
 * =========================
 *
 * Functions:
 * - public.ensure_site
 * - public.get_site
 * - public.ensure_site_page
 * - public.get_site_page
 * - public.ensure_site_nav
 * - public.get_site_nav
 *
 * Component: keen_docs
 */

set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;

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
