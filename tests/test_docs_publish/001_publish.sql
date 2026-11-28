set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;

-- Every row this suite writes uses created_by 'pubtest' and doc set code 'pubtest-set'.

-- ============================================================================
-- TEST 1: a set has at most one default variant; setting a new one moves the flag
-- ============================================================================
DO $$
DECLARE
    __defaults integer;
    __default_code text;
BEGIN
    RAISE NOTICE 'TEST 1: single default variant';
    PERFORM public.ensure_doc_variant('pubtest', 't1', 'pubtest-set', '1.x', _is_default := true);
    PERFORM public.ensure_doc_variant('pubtest', 't1', 'pubtest-set', '2.x', _is_default := true);

    SELECT count(*) FROM public.doc_variant v
        JOIN public.doc_set s ON s.doc_set_id = v.doc_set_id
    WHERE s.code = 'pubtest-set' AND v.is_default INTO __defaults;
    SELECT __code FROM public.get_default_variant('pubtest-set') INTO __default_code;

    IF __defaults = 1 AND __default_code = '2.x' THEN
        RAISE NOTICE '  PASS: one default (2.x)';
    ELSE
        RAISE EXCEPTION '  FAIL: defaults=%, default=%', __defaults, __default_code;
    END IF;

    -- re-ensuring without _is_default leaves the flag alone
    PERFORM public.ensure_doc_variant('pubtest', 't1', 'pubtest-set', '1.x', _title := 'v1');
    SELECT __code FROM public.get_default_variant('pubtest-set') INTO __default_code;
    IF __default_code = '2.x' THEN
        RAISE NOTICE '  PASS: null _is_default keeps the current default';
    ELSE
        RAISE EXCEPTION '  FAIL: default moved to %', __default_code;
    END IF;
END $$;

-- ============================================================================
-- TEST 2: nav leaves target a page OR a url; urls are http(s) or site-relative
-- ============================================================================
DO $$
DECLARE
    ___url text;
BEGIN
    RAISE NOTICE 'TEST 2: nav url leaves';
    PERFORM public.ensure_doc_nav('pubtest', 't2', 'pubtest-set', 'links', 'Links', _is_section := true);
    PERFORM public.ensure_doc_nav('pubtest', 't2', 'pubtest-set', 'links/repo', 'Repo',
                                  _url := 'https://github.com/keenmate/web-multiselect');

    SELECT n.__url FROM public.get_doc_nav('pubtest-set') n WHERE n.__node_path = 'links.repo' INTO ___url;
    IF ___url = 'https://github.com/keenmate/web-multiselect' THEN
        RAISE NOTICE '  PASS: url leaf stored and returned by get_doc_nav';
    ELSE
        RAISE EXCEPTION '  FAIL: url=%', ___url;
    END IF;

    BEGIN
        PERFORM public.ensure_doc_nav('pubtest', 't2', 'pubtest-set', 'links/both', 'Both',
                                      _slug := 'index', _url := 'https://example.com');
        RAISE EXCEPTION '  FAIL: slug + url accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '  PASS: slug + url rejected';
    END;

    BEGIN
        PERFORM public.ensure_doc_nav('pubtest', 't2', 'pubtest-set', 'links/xss', 'XSS',
                                      _url := 'javascript:alert(1)');
        RAISE EXCEPTION '  FAIL: javascript: url accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '  PASS: javascript: url rejected';
    END;

    BEGIN
        PERFORM public.ensure_doc_nav('pubtest', 't2', 'pubtest-set', 'sec', 'Section',
                                      _is_section := true, _url := 'https://example.com');
        RAISE EXCEPTION '  FAIL: section with a url accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '  PASS: section with a url rejected';
    END;

    BEGIN
        PERFORM public.ensure_doc_nav('pubtest', 't2', 'pubtest-set', 'links/none', 'Nowhere');
        RAISE EXCEPTION '  FAIL: leaf without a target accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE '  PASS: leaf without a target rejected';
    END;
END $$;

-- ============================================================================
-- TEST 3: assets dedup across variants; set-wide assets are addressed by a null variant
-- ============================================================================
DO $$
DECLARE
    __first boolean;
    __second boolean;
    __count integer;
    ___content bytea;
BEGIN
    RAISE NOTICE 'TEST 3: assets';
    SELECT __deduped FROM public.ensure_doc_asset('pubtest', 't3', 'pubtest-set', '1.x', 'data.json',
                                                  convert_to('{"pubtest":3}', 'UTF8')) INTO __first;
    SELECT __deduped FROM public.ensure_doc_asset('pubtest', 't3', 'pubtest-set', '2.x', 'data.json',
                                                  convert_to('{"pubtest":3}', 'UTF8')) INTO __second;
    IF NOT __first AND __second THEN
        RAISE NOTICE '  PASS: second variant reused the blob';
    ELSE
        RAISE EXCEPTION '  FAIL: deduped first=% second=%', __first, __second;
    END IF;

    PERFORM public.ensure_doc_asset('pubtest', 't3', 'pubtest-set', null, 'logo.svg',
                                    convert_to('<svg pubtest/>', 'UTF8'));
    SELECT count(*) FROM public.list_doc_assets('pubtest-set', null) INTO __count;
    SELECT a.__content FROM public.get_doc_asset('pubtest-set', null, 'logo.svg') a INTO ___content;
    IF __count = 1 AND convert_from(___content, 'UTF8') = '<svg pubtest/>' THEN
        RAISE NOTICE '  PASS: set-wide asset listed and fetched';
    ELSE
        RAISE EXCEPTION '  FAIL: set-wide count=%, content=%', __count, ___content;
    END IF;

    -- re-publishing the same path upserts, never duplicates
    PERFORM public.ensure_doc_asset('pubtest', 't3', 'pubtest-set', null, 'logo.svg',
                                    convert_to('<svg pubtest v2/>', 'UTF8'));
    SELECT count(*) FROM public.list_doc_assets('pubtest-set', null) INTO __count;
    IF __count = 1 THEN
        RAISE NOTICE '  PASS: same path re-published in place';
    ELSE
        RAISE EXCEPTION '  FAIL: % set-wide rows after re-publish', __count;
    END IF;
END $$;

-- ============================================================================
-- TEST 4: pruning removes exactly the named page / asset / nav
-- ============================================================================
DO $$
DECLARE
    __slugs text;
    __deleted bigint;
    __nav_deleted integer;
BEGIN
    RAISE NOTICE 'TEST 4: pruning';
    PERFORM public.ensure_document('pubtest', 't4', 'pubtest-set', '2.x', 'index', 'Index',
                                   E'---\ntitle: Index\n---\n# pubtest index');
    PERFORM public.ensure_document('pubtest', 't4', 'pubtest-set', '2.x', 'features/basic', 'Basic',
                                   E'---\ntitle: Basic\n---\n# pubtest basic, nested slug');

    SELECT __document_id FROM public.delete_document('pubtest', 't4', 'pubtest-set', '2.x', 'index') INTO __deleted;
    SELECT string_agg(__slug, ',') FROM public.list_documents('pubtest-set', '2.x') INTO __slugs;
    IF __deleted IS NOT NULL AND __slugs = 'features/basic' THEN
        RAISE NOTICE '  PASS: deleted index, nested slug features/basic kept';
    ELSE
        RAISE EXCEPTION '  FAIL: deleted=%, remaining=%', __deleted, __slugs;
    END IF;

    SELECT __document_id FROM public.delete_document('pubtest', 't4', 'pubtest-set', '2.x', 'nope') INTO __deleted;
    IF __deleted IS NULL THEN
        RAISE NOTICE '  PASS: deleting a missing page is a no-op';
    ELSE
        RAISE EXCEPTION '  FAIL: deleted id % for a missing slug', __deleted;
    END IF;

    PERFORM public.delete_doc_asset('pubtest', 't4', 'pubtest-set', '1.x', 'data.json');
    IF NOT EXISTS (SELECT 1 FROM public.list_doc_assets('pubtest-set', '1.x'))
       AND EXISTS (SELECT 1 FROM public.list_doc_assets('pubtest-set', '2.x')) THEN
        RAISE NOTICE '  PASS: asset pruned from 1.x only';
    ELSE
        RAISE EXCEPTION '  FAIL: asset prune touched the wrong variant';
    END IF;

    SELECT __deleted_count FROM public.delete_doc_nav('pubtest', 't4', 'pubtest-set') INTO __nav_deleted;
    IF __nav_deleted = 2 AND NOT EXISTS (SELECT 1 FROM public.get_doc_nav('pubtest-set')) THEN
        RAISE NOTICE '  PASS: nav cleared (% nodes)', __nav_deleted;
    ELSE
        RAISE EXCEPTION '  FAIL: nav deleted=%', __nav_deleted;
    END IF;
END $$;

-- ============================================================================
-- TEST 5: unreferenced blobs are collected; shared ones survive
-- ============================================================================
DO $$
DECLARE
    __pruned_sha text := 'sha256:' || encode(sha256(convert_to(E'---\ntitle: Index\n---\n# pubtest index', 'UTF8')), 'hex');
    __shared_sha text := 'sha256:' || encode(sha256(convert_to('{"pubtest":3}', 'UTF8')), 'hex');
    __deleted integer;
BEGIN
    RAISE NOTICE 'TEST 5: blob collection';
    SELECT __deleted_count FROM public.delete_unreferenced_content_blobs('pubtest', 't5') INTO __deleted;

    IF NOT EXISTS (SELECT 1 FROM public.content_blob WHERE sha = __pruned_sha)
       AND EXISTS (SELECT 1 FROM public.content_blob WHERE sha = __shared_sha) THEN
        RAISE NOTICE '  PASS: pruned page''s blob collected, still-used blob kept (% collected)', __deleted;
    ELSE
        RAISE EXCEPTION '  FAIL: blob collection wrong';
    END IF;
END $$;
