set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;

-- ============================================================================
-- CLEANUP: remove the pubtest-set doc set and every blob only it used
-- ============================================================================
DO $$
BEGIN
    RAISE NOTICE '';
    RAISE NOTICE 'CLEANUP: Removing pubtest data...';

    DELETE FROM public.doc_asset a USING public.doc_set s
    WHERE a.doc_set_id = s.doc_set_id AND s.code = 'pubtest-set';
    DELETE FROM public.document d USING public.doc_variant v, public.doc_set s
    WHERE d.doc_variant_id = v.doc_variant_id AND v.doc_set_id = s.doc_set_id AND s.code = 'pubtest-set';
    DELETE FROM public.doc_nav n USING public.doc_set s
    WHERE n.doc_set_id = s.doc_set_id AND s.code = 'pubtest-set';
    DELETE FROM public.doc_variant v USING public.doc_set s
    WHERE v.doc_set_id = s.doc_set_id AND s.code = 'pubtest-set';
    DELETE FROM public.doc_set WHERE code = 'pubtest-set';

    PERFORM public.delete_unreferenced_content_blobs('pubtest', 'cleanup');

    RAISE NOTICE 'CLEANUP: done';
END $$;
