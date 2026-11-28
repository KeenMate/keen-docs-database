/*
 * keen-docs content — internal helpers
 * ====================================
 *
 * Derive search text and keywords from a stored page; called by ensure_document.
 *
 * Functions:
 * - internal.markdown_to_search_text - .md -> indexable prose
 * - internal.document_keywords       - front matter -> keyword string (weight B)
 *
 * Component: keen_docs
 */

set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;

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
