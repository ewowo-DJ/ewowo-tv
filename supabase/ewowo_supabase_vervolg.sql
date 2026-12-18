-- ewowo: vervolg van de setup, vanaf Nuvio-onderdeel 7 (0 t/m 6 staan er al).
-- Gegenereerd door supabase/build_setup.py.

-- >>>>>>>>>>>>>>>> 00000000000007_clean_account_restore.sql
BEGIN;

-- A replace-mode account restore must reproduce the backup exactly. Profile
-- inserts normally seed instance defaults, which can collide with backed-up
-- addon URLs and can also make an intentionally empty backup non-empty.
CREATE OR REPLACE FUNCTION public.handle_new_profile_default_addons()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
    catalog_url text := public.nuvio_default_catalog_url();
BEGIN
    IF current_setting('nuvio.skip_profile_defaults', true) = 'on' THEN
        RETURN new;
    END IF;

    IF new.uses_primary_addons = false THEN
        INSERT INTO public.addons (user_id, profile_id, url, name, enabled, sort_order)
        SELECT new.user_id, new.profile_index, catalog_url, 'Nuvio Catalog Addon', true, 0
        WHERE NOT EXISTS (
            SELECT 1
            FROM public.addons
            WHERE user_id = new.user_id
              AND profile_id = new.profile_index
              AND md5(url) = md5(catalog_url)
        );

        INSERT INTO public.addons (user_id, profile_id, url, name, enabled, sort_order)
        SELECT new.user_id, new.profile_index, 'https://opensubtitles-v3.strem.io', 'OpenSubtitles v3', true, 1
        WHERE NOT EXISTS (
            SELECT 1
            FROM public.addons
            WHERE user_id = new.user_id
              AND profile_id = new.profile_index
              AND md5(url) = md5('https://opensubtitles-v3.strem.io')
        );
    END IF;

    RETURN new;
END;
$$;

-- Function-level settings are scoped to each invocation and restored on exit,
-- so concurrent profile creation retains the normal default-seeding behavior.
CREATE OR REPLACE FUNCTION public.sync_restore_account_backup(p_backup jsonb, p_mode text DEFAULT 'replace'::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
DECLARE
    v_owner uuid;
    v_mode text;
    v_version integer;
    v_data jsonb;
    v_key text;
    v_counts jsonb;
BEGIN
    -- ewowo: vervangt 'ALTER FUNCTION ... SET nuvio.skip_profile_defaults' (mag niet op Supabase Cloud)
    PERFORM set_config('nuvio.skip_profile_defaults', 'on', true);
    v_owner := public.get_sync_owner();

    IF v_owner IS NULL THEN
        RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '28000';
    END IF;

    v_mode := lower(COALESCE(NULLIF(btrim(p_mode), ''), 'replace'));

    IF v_mode <> 'replace' THEN
        RAISE EXCEPTION 'Unsupported restore mode: %. Only replace is supported.', v_mode
            USING ERRCODE = '22023';
    END IF;

    IF p_backup IS NULL OR jsonb_typeof(p_backup) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Invalid Nuvio backup file' USING ERRCODE = '22023';
    END IF;

    IF p_backup->>'format' IS DISTINCT FROM 'nuvio_account_backup' THEN
        RAISE EXCEPTION 'Unsupported Nuvio backup format' USING ERRCODE = '22023';
    END IF;

    IF COALESCE(p_backup->>'version', '') !~ '^[0-9]+$' THEN
        RAISE EXCEPTION 'Unsupported Nuvio backup version' USING ERRCODE = '22023';
    END IF;

    v_version := (p_backup->>'version')::integer;

    IF v_version <> 1 THEN
        RAISE EXCEPTION 'Unsupported Nuvio backup version: %', v_version
            USING ERRCODE = '22023';
    END IF;

    v_data := COALESCE(p_backup->'data', '{}'::jsonb);

    IF jsonb_typeof(v_data) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Invalid Nuvio backup data' USING ERRCODE = '22023';
    END IF;

    FOREACH v_key IN ARRAY ARRAY[
        'profiles',
        'addons',
        'plugins',
        'library_items',
        'watch_progress',
        'watched_items',
        'profile_settings_blobs',
        'home_catalog_settings',
        'collections',
        'profile_tracker_settings'
    ]
    LOOP
        IF v_data ? v_key AND jsonb_typeof(v_data->v_key) IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'Invalid Nuvio backup data section: %', v_key
                USING ERRCODE = '22023';
        END IF;
    END LOOP;

    INSERT INTO public.watch_progress_events (
        user_id,
        profile_id,
        operation,
        progress_key,
        content_id,
        content_type,
        video_id,
        season,
        episode,
        position,
        duration,
        last_watched
    )
    SELECT
        user_id,
        profile_id,
        'delete',
        progress_key,
        content_id,
        content_type,
        COALESCE(video_id, ''),
        season,
        episode,
        COALESCE(position, 0),
        COALESCE(duration, 0),
        COALESCE(last_watched, 0)
    FROM public.watch_progress
    WHERE user_id = v_owner;

    INSERT INTO public.watched_item_events (
        user_id,
        profile_id,
        operation,
        content_id,
        content_type,
        title,
        season,
        episode,
        watched_at
    )
    SELECT
        user_id,
        profile_id,
        'delete',
        content_id,
        content_type,
        COALESCE(title, ''),
        season,
        episode,
        COALESCE(watched_at, 0)
    FROM public.watched_items
    WHERE user_id = v_owner;

    DELETE FROM public.profile_tracker_settings WHERE user_id = v_owner;
    DELETE FROM public.home_catalog_settings WHERE user_id = v_owner;
    DELETE FROM public.profile_settings_blobs WHERE user_id = v_owner;
    DELETE FROM public.collections WHERE user_id = v_owner;
    DELETE FROM public.library_items WHERE user_id = v_owner;
    DELETE FROM public.watch_progress WHERE user_id = v_owner;
    DELETE FROM public.watched_items WHERE user_id = v_owner;
    DELETE FROM public.addons WHERE user_id = v_owner;
    DELETE FROM public.plugins WHERE user_id = v_owner;
    DELETE FROM public.profiles WHERE user_id = v_owner;

    INSERT INTO public.profiles (
        user_id,
        profile_index,
        profile_id,
        name,
        avatar_color_hex,
        uses_primary_addons,
        uses_primary_plugins,
        avatar_id,
        avatar_url,
        created_at,
        updated_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_index', '')::integer, 1),
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, NULLIF(item.value->>'profile_index', '')::integer, 1),
        COALESCE(item.value->>'name', ''),
        COALESCE(NULLIF(item.value->>'avatar_color_hex', ''), '#1E88E5'),
        CASE
            WHEN COALESCE(NULLIF(item.value->>'profile_index', '')::integer, 1) = 1 THEN false
            ELSE COALESCE((item.value->>'uses_primary_addons')::boolean, false)
        END,
        CASE
            WHEN COALESCE(NULLIF(item.value->>'profile_index', '')::integer, 1) = 1 THEN false
            ELSE COALESCE((item.value->>'uses_primary_plugins')::boolean, false)
        END,
        avatar.id,
        NULLIF(item.value->>'avatar_url', ''),
        COALESCE(NULLIF(item.value->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(item.value->>'updated_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'profiles', '[]'::jsonb)) AS item(value)
    LEFT JOIN public.avatar_catalog AS avatar
        ON avatar.id = NULLIF(item.value->>'avatar_id', '')
    WHERE jsonb_typeof(item.value) = 'object';

    INSERT INTO public.addons (
        user_id,
        profile_id,
        url,
        name,
        enabled,
        sort_order,
        created_at,
        updated_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        NULLIF(item.value->>'url', ''),
        NULLIF(item.value->>'name', ''),
        COALESCE((item.value->>'enabled')::boolean, true),
        COALESCE(NULLIF(item.value->>'sort_order', '')::integer, 0),
        COALESCE(NULLIF(item.value->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(item.value->>'updated_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'addons', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object'
        AND NULLIF(item.value->>'url', '') IS NOT NULL;

    INSERT INTO public.plugins (
        user_id,
        profile_id,
        url,
        name,
        enabled,
        sort_order,
        repo_type,
        created_at,
        updated_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        NULLIF(item.value->>'url', ''),
        NULLIF(item.value->>'name', ''),
        COALESCE((item.value->>'enabled')::boolean, true),
        COALESCE(NULLIF(item.value->>'sort_order', '')::integer, 0),
        NULLIF(item.value->>'repo_type', ''),
        COALESCE(NULLIF(item.value->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(item.value->>'updated_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'plugins', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object'
        AND NULLIF(item.value->>'url', '') IS NOT NULL;

    INSERT INTO public.library_items (
        user_id,
        profile_id,
        content_id,
        content_type,
        name,
        poster,
        poster_shape,
        background,
        description,
        release_info,
        imdb_rating,
        genres,
        addon_base_url,
        added_at,
        created_at,
        updated_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        NULLIF(item.value->>'content_id', ''),
        NULLIF(item.value->>'content_type', ''),
        COALESCE(item.value->>'name', ''),
        NULLIF(item.value->>'poster', ''),
        COALESCE(NULLIF(item.value->>'poster_shape', ''), 'POSTER'),
        NULLIF(item.value->>'background', ''),
        NULLIF(item.value->>'description', ''),
        NULLIF(item.value->>'release_info', ''),
        NULLIF(item.value->>'imdb_rating', '')::real,
        CASE
            WHEN jsonb_typeof(item.value->'genres') = 'array'
                THEN ARRAY(SELECT jsonb_array_elements_text(item.value->'genres'))
            ELSE '{}'::text[]
        END,
        NULLIF(item.value->>'addon_base_url', ''),
        COALESCE(NULLIF(item.value->>'added_at', '')::bigint, 0),
        COALESCE(NULLIF(item.value->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(item.value->>'updated_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'library_items', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object'
        AND NULLIF(item.value->>'content_id', '') IS NOT NULL
        AND NULLIF(item.value->>'content_type', '') IS NOT NULL;

    INSERT INTO public.watch_progress (
        user_id,
        profile_id,
        content_id,
        content_type,
        video_id,
        season,
        episode,
        position,
        duration,
        last_watched,
        progress_key
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        NULLIF(item.value->>'content_id', ''),
        NULLIF(item.value->>'content_type', ''),
        COALESCE(item.value->>'video_id', ''),
        NULLIF(item.value->>'season', '')::integer,
        NULLIF(item.value->>'episode', '')::integer,
        COALESCE(NULLIF(item.value->>'position', '')::bigint, 0),
        COALESCE(NULLIF(item.value->>'duration', '')::bigint, 0),
        COALESCE(NULLIF(item.value->>'last_watched', '')::bigint, 0),
        NULLIF(item.value->>'progress_key', '')
    FROM jsonb_array_elements(COALESCE(v_data->'watch_progress', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object'
        AND NULLIF(item.value->>'content_id', '') IS NOT NULL
        AND NULLIF(item.value->>'content_type', '') IS NOT NULL
        AND NULLIF(item.value->>'progress_key', '') IS NOT NULL;

    INSERT INTO public.watched_items (
        user_id,
        profile_id,
        content_id,
        content_type,
        title,
        season,
        episode,
        watched_at,
        created_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        NULLIF(item.value->>'content_id', ''),
        COALESCE(NULLIF(item.value->>'content_type', ''), 'movie'),
        COALESCE(item.value->>'title', ''),
        NULLIF(item.value->>'season', '')::integer,
        NULLIF(item.value->>'episode', '')::integer,
        COALESCE(NULLIF(item.value->>'watched_at', '')::bigint, 0),
        COALESCE(NULLIF(item.value->>'created_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'watched_items', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object'
        AND NULLIF(item.value->>'content_id', '') IS NOT NULL;

    INSERT INTO public.profile_settings_blobs (
        user_id,
        profile_id,
        platform,
        settings_json,
        created_at,
        updated_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        COALESCE(NULLIF(item.value->>'platform', ''), 'tv'),
        CASE
            WHEN item.value ? 'settings_json' AND jsonb_typeof(item.value->'settings_json') <> 'null'
                THEN item.value->'settings_json'
            ELSE '{}'::jsonb
        END,
        COALESCE(NULLIF(item.value->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(item.value->>'updated_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'profile_settings_blobs', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object';

    INSERT INTO public.home_catalog_settings (
        user_id,
        profile_id,
        platform,
        settings_json,
        updated_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        COALESCE(NULLIF(item.value->>'platform', ''), 'tv'),
        CASE
            WHEN item.value ? 'settings_json' AND jsonb_typeof(item.value->'settings_json') <> 'null'
                THEN item.value->'settings_json'
            ELSE '{}'::jsonb
        END,
        COALESCE(NULLIF(item.value->>'updated_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'home_catalog_settings', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object';

    INSERT INTO public.collections (
        user_id,
        profile_id,
        collections_json,
        created_at,
        updated_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        CASE
            WHEN jsonb_typeof(item.value->'collections_json') = 'array'
                THEN item.value->'collections_json'
            ELSE '[]'::jsonb
        END,
        COALESCE(NULLIF(item.value->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(item.value->>'updated_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'collections', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object';

    INSERT INTO public.profile_tracker_settings (
        user_id,
        profile_id,
        tracker,
        enabled_statuses,
        row_order,
        send_progress,
        updated_at
    )
    SELECT
        v_owner,
        COALESCE(NULLIF(item.value->>'profile_id', '')::integer, 1),
        NULLIF(item.value->>'tracker', ''),
        CASE
            WHEN jsonb_typeof(item.value->'enabled_statuses') = 'array'
                THEN ARRAY(SELECT jsonb_array_elements_text(item.value->'enabled_statuses'))
            ELSE '{}'::text[]
        END,
        CASE
            WHEN jsonb_typeof(item.value->'row_order') = 'array'
                THEN ARRAY(SELECT jsonb_array_elements_text(item.value->'row_order'))
            ELSE '{}'::text[]
        END,
        COALESCE((item.value->>'send_progress')::boolean, true),
        COALESCE(NULLIF(item.value->>'updated_at', '')::timestamptz, now())
    FROM jsonb_array_elements(COALESCE(v_data->'profile_tracker_settings', '[]'::jsonb)) AS item(value)
    WHERE jsonb_typeof(item.value) = 'object'
        AND NULLIF(item.value->>'tracker', '') IS NOT NULL;

    INSERT INTO public.watch_progress_events (
        user_id,
        profile_id,
        operation,
        progress_key,
        content_id,
        content_type,
        video_id,
        season,
        episode,
        position,
        duration,
        last_watched
    )
    SELECT
        user_id,
        profile_id,
        'upsert',
        progress_key,
        content_id,
        content_type,
        COALESCE(video_id, ''),
        season,
        episode,
        COALESCE(position, 0),
        COALESCE(duration, 0),
        COALESCE(last_watched, 0)
    FROM public.watch_progress
    WHERE user_id = v_owner;

    INSERT INTO public.watched_item_events (
        user_id,
        profile_id,
        operation,
        content_id,
        content_type,
        title,
        season,
        episode,
        watched_at
    )
    SELECT
        user_id,
        profile_id,
        'upsert',
        content_id,
        content_type,
        COALESCE(title, ''),
        season,
        episode,
        COALESCE(watched_at, 0)
    FROM public.watched_items
    WHERE user_id = v_owner;

    v_counts := jsonb_build_object(
        'profiles', (SELECT COUNT(*) FROM public.profiles WHERE user_id = v_owner),
        'addons', (SELECT COUNT(*) FROM public.addons WHERE user_id = v_owner),
        'plugins', (SELECT COUNT(*) FROM public.plugins WHERE user_id = v_owner),
        'library_items', (SELECT COUNT(*) FROM public.library_items WHERE user_id = v_owner),
        'watch_progress', (SELECT COUNT(*) FROM public.watch_progress WHERE user_id = v_owner),
        'watched_items', (SELECT COUNT(*) FROM public.watched_items WHERE user_id = v_owner),
        'profile_settings_blobs', (SELECT COUNT(*) FROM public.profile_settings_blobs WHERE user_id = v_owner),
        'home_catalog_settings', (SELECT COUNT(*) FROM public.home_catalog_settings WHERE user_id = v_owner),
        'collections', (SELECT COUNT(*) FROM public.collections WHERE user_id = v_owner),
        'profile_tracker_settings', (SELECT COUNT(*) FROM public.profile_tracker_settings WHERE user_id = v_owner)
    );

    RETURN jsonb_build_object(
        'restored_at', to_jsonb(now()),
        'mode', v_mode,
        'counts', v_counts,
        'sensitive_data_excluded', COALESCE(p_backup->'sensitive_data_excluded', '[]'::jsonb)
    );
END;
$_$;

INSERT INTO nuvio_migrations.schema_migrations (version)
VALUES ('00000000000007')
ON CONFLICT (version) DO NOTHING;

COMMIT;

-- >>>>>>>>>>>>>>>> 00000000000008_client_rpc_permissions.sql
BEGIN;

-- These client RPCs were added to the refreshed baseline after the explicit
-- authenticated-function allowlist. Migration 00000000000004 consequently
-- revoked their baseline grants without restoring them.
REVOKE ALL ON FUNCTION public.list_my_sessions() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.register_current_device(text, text, text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.register_current_session(text, text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.revoke_my_session(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.sync_delete_library_items(jsonb, integer, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.sync_get_library_delta_cursor(integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.sync_pull_library_delta(integer, bigint, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.sync_push_library_items(jsonb, integer, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.sync_seed_provider_credentials(integer, jsonb, text) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.list_my_sessions() TO authenticated;
GRANT EXECUTE ON FUNCTION public.register_current_device(text, text, text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.register_current_session(text, text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.revoke_my_session(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.sync_delete_library_items(jsonb, integer, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.sync_get_library_delta_cursor(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.sync_pull_library_delta(integer, bigint, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.sync_push_library_items(jsonb, integer, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.sync_seed_provider_credentials(integer, jsonb, text) TO authenticated;

INSERT INTO nuvio_migrations.schema_migrations (version)
VALUES ('00000000000008')
ON CONFLICT (version) DO NOTHING;

COMMIT;

-- >>>>>>>>>>>>>>>> 00000000000009_guard_profile_settings_writes.sql
BEGIN;

-- Dashboard edits include the timestamp of the settings snapshot they loaded.
-- Reject the write when another client has saved newer settings in the
-- meantime, rather than silently replacing those changes.
CREATE OR REPLACE FUNCTION public.sync_push_profile_settings_blob_guarded(
    p_profile_id integer,
    p_settings_json jsonb,
    p_platform text,
    p_expected_updated_at timestamptz
)
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
    v_user_id uuid := public.get_sync_owner();
    v_current_updated_at timestamptz;
    v_saved_updated_at timestamptz;
BEGIN
    IF p_profile_id < 1 OR p_profile_id > 6 THEN
        RAISE EXCEPTION 'Invalid profile id' USING ERRCODE = '22023';
    END IF;

    SELECT settings.updated_at
    INTO v_current_updated_at
    FROM public.profile_settings_blobs AS settings
    WHERE settings.user_id = v_user_id
      AND settings.profile_id = p_profile_id
      AND settings.platform = p_platform
    FOR UPDATE;

    IF FOUND THEN
        IF p_expected_updated_at IS NULL
           OR v_current_updated_at IS DISTINCT FROM p_expected_updated_at THEN
            RAISE EXCEPTION 'Settings changed on another device. Reload and try again.'
                USING ERRCODE = '40001';
        END IF;
    ELSIF p_expected_updated_at IS NOT NULL THEN
        RAISE EXCEPTION 'Settings changed on another device. Reload and try again.'
            USING ERRCODE = '40001';
    END IF;

    PERFORM public.sync_push_profile_settings_blob(
        p_profile_id,
        p_settings_json,
        p_platform
    );

    SELECT settings.updated_at
    INTO v_saved_updated_at
    FROM public.profile_settings_blobs AS settings
    WHERE settings.user_id = v_user_id
      AND settings.profile_id = p_profile_id
      AND settings.platform = p_platform;

    RETURN v_saved_updated_at;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_push_profile_settings_blob_guarded(
    integer,
    jsonb,
    text,
    timestamptz
) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.sync_push_profile_settings_blob_guarded(
    integer,
    jsonb,
    text,
    timestamptz
) TO authenticated, service_role;

COMMENT ON FUNCTION public.sync_push_profile_settings_blob_guarded(
    integer,
    jsonb,
    text,
    timestamptz
) IS
    'Writes a settings snapshot only when it still matches the version read by the dashboard, preventing a stale save from replacing newer client settings.';

-- Existing PostgREST containers should expose the new RPC immediately after
-- an upgrade, without requiring operators to restart the stack.
NOTIFY pgrst, 'reload schema';

INSERT INTO nuvio_migrations.schema_migrations (version)
VALUES ('00000000000009')
ON CONFLICT (version) DO NOTHING;

COMMIT;

-- >>>>>>>>>>>>>>>> 00000000000010_dashboard_profile_patch.sql
BEGIN;

-- The account dashboard sends a sparse profile patch instead of replacing the
-- complete profile list. Keep the hosted RPC signature so the same dashboard
-- image works here, while limiting visual choices to self-hosted capabilities.
DROP FUNCTION IF EXISTS public.sync_patch_profile(
    integer,
    text,
    text,
    boolean,
    boolean,
    text,
    boolean,
    text,
    boolean,
    text,
    boolean,
    text,
    boolean
);

CREATE FUNCTION public.sync_patch_profile(
    p_profile_id integer,
    p_name text DEFAULT NULL,
    p_avatar_color_hex text DEFAULT NULL,
    p_uses_primary_addons boolean DEFAULT NULL,
    p_uses_primary_plugins boolean DEFAULT NULL,
    p_avatar_url text DEFAULT NULL,
    p_avatar_url_provided boolean DEFAULT false,
    p_avatar_id text DEFAULT NULL,
    p_avatar_id_provided boolean DEFAULT false,
    p_profile_background_id text DEFAULT NULL,
    p_profile_background_id_provided boolean DEFAULT false,
    p_profile_background_url text DEFAULT NULL,
    p_profile_background_url_provided boolean DEFAULT false
)
RETURNS TABLE (
    id uuid,
    user_id uuid,
    profile_index integer,
    name text,
    avatar_color_hex text,
    uses_primary_addons boolean,
    uses_primary_plugins boolean,
    avatar_id text,
    avatar_url text,
    profile_background_id text,
    profile_background_url text,
    created_at timestamptz,
    updated_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
    v_user_id uuid := public.get_sync_owner();
    v_avatar_id text := NULLIF(btrim(COALESCE(p_avatar_id, '')), '');
    v_avatar_url text := NULLIF(btrim(COALESCE(p_avatar_url, '')), '');
    v_background_id text := NULLIF(btrim(COALESCE(p_profile_background_id, '')), '');
    v_background_url text := NULLIF(btrim(COALESCE(p_profile_background_url, '')), '');
BEGIN
    IF p_profile_id < 1 OR p_profile_id > 6 THEN
        RAISE EXCEPTION 'Invalid profile id' USING ERRCODE = '22023';
    END IF;

    IF p_name IS NOT NULL AND btrim(p_name) = '' THEN
        RAISE EXCEPTION 'Profile name cannot be empty' USING ERRCODE = '22023';
    END IF;

    IF p_avatar_url_provided
       AND v_avatar_url IS NOT NULL
       AND (
           char_length(v_avatar_url) > 2048
           OR v_avatar_url !~* '^https?://\S+$'
       ) THEN
        RAISE EXCEPTION 'Enter a valid http:// or https:// avatar image URL'
            USING ERRCODE = '22023';
    END IF;

    IF p_avatar_id_provided
       AND v_avatar_id IS NOT NULL
       AND NOT EXISTS (
           SELECT 1
           FROM public.avatar_catalog AS avatar
           WHERE avatar.id = v_avatar_id
             AND avatar.is_active
       ) THEN
        RAISE EXCEPTION 'This profile avatar is not available on this server'
            USING ERRCODE = '42501';
    END IF;

    IF p_profile_background_url_provided
       AND v_background_url IS NOT NULL
       AND (
           char_length(v_background_url) > 2048
           OR v_background_url !~* '^https?://\S+$'
       ) THEN
        RAISE EXCEPTION 'Enter a valid http:// or https:// profile background image URL'
            USING ERRCODE = '22023';
    END IF;

    IF (p_profile_background_id_provided AND v_background_id IS NOT NULL)
       OR (p_profile_background_url_provided AND v_background_url IS NOT NULL) THEN
        RAISE EXCEPTION 'Profile backgrounds are not available on self-hosted Nuvio'
            USING ERRCODE = '0A000';
    END IF;

    IF p_name IS NULL
       AND p_avatar_color_hex IS NULL
       AND p_uses_primary_addons IS NULL
       AND p_uses_primary_plugins IS NULL
       AND NOT p_avatar_url_provided
       AND NOT p_avatar_id_provided THEN
        RETURN QUERY
        SELECT
            profile.id,
            profile.user_id,
            profile.profile_index,
            profile.name,
            profile.avatar_color_hex,
            profile.uses_primary_addons,
            profile.uses_primary_plugins,
            profile.avatar_id,
            profile.avatar_url,
            NULL::text,
            NULL::text,
            profile.created_at,
            profile.updated_at
        FROM public.profiles AS profile
        WHERE profile.user_id = v_user_id
          AND profile.profile_index = p_profile_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Profile not found' USING ERRCODE = 'P0002';
        END IF;
        RETURN;
    END IF;

    RETURN QUERY
    UPDATE public.profiles AS profile
    SET
        name = CASE
            WHEN p_name IS NULL THEN profile.name
            ELSE btrim(p_name)
        END,
        avatar_color_hex = CASE
            WHEN p_avatar_color_hex IS NULL THEN profile.avatar_color_hex
            ELSE btrim(p_avatar_color_hex)
        END,
        uses_primary_addons = CASE
            WHEN profile.profile_index = 1 THEN false
            ELSE COALESCE(p_uses_primary_addons, profile.uses_primary_addons)
        END,
        uses_primary_plugins = CASE
            WHEN profile.profile_index = 1 THEN false
            ELSE COALESCE(p_uses_primary_plugins, profile.uses_primary_plugins)
        END,
        avatar_id = CASE
            WHEN p_avatar_url_provided AND v_avatar_url IS NOT NULL THEN NULL
            WHEN p_avatar_id_provided THEN v_avatar_id
            WHEN p_avatar_url_provided THEN NULL
            ELSE profile.avatar_id
        END,
        avatar_url = CASE
            WHEN p_avatar_url_provided THEN v_avatar_url
            WHEN p_avatar_id_provided THEN NULL
            ELSE profile.avatar_url
        END,
        updated_at = now()
    WHERE profile.user_id = v_user_id
      AND profile.profile_index = p_profile_id
    RETURNING
        profile.id,
        profile.user_id,
        profile.profile_index,
        profile.name,
        profile.avatar_color_hex,
        profile.uses_primary_addons,
        profile.uses_primary_plugins,
        profile.avatar_id,
        profile.avatar_url,
        NULL::text,
        NULL::text,
        profile.created_at,
        profile.updated_at;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Profile not found' USING ERRCODE = 'P0002';
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_patch_profile(
    integer,
    text,
    text,
    boolean,
    boolean,
    text,
    boolean,
    text,
    boolean,
    text,
    boolean,
    text,
    boolean
) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.sync_patch_profile(
    integer,
    text,
    text,
    boolean,
    boolean,
    text,
    boolean,
    text,
    boolean,
    text,
    boolean,
    text,
    boolean
) TO authenticated, service_role;

COMMENT ON FUNCTION public.sync_patch_profile(
    integer,
    text,
    text,
    boolean,
    boolean,
    text,
    boolean,
    text,
    boolean,
    text,
    boolean,
    text,
    boolean
) IS
    'Updates only profile fields explicitly changed by the account dashboard. Self-hosted servers accept catalog or custom avatars and do not expose membership backgrounds.';

-- Existing PostgREST containers should expose the new RPC immediately after
-- an upgrade, without requiring operators to restart the stack.
NOTIFY pgrst, 'reload schema';

INSERT INTO nuvio_migrations.schema_migrations (version)
VALUES ('00000000000010')
ON CONFLICT (version) DO NOTHING;

COMMIT;

-- >>>>>>>>>>>>>>>> 00000000000011_hosted_sync_updates.sql
BEGIN;

-- Client sync changes that shipped on the hosted backend after
-- 00000000000010. Hosted-only features (memberships, profile backgrounds,
-- supporter tooling) stay out of self-hosted Nuvio.

-------------------------------------------------------------------------------
-- Profile pushes must never delete profiles.
--
-- A profile payload can be empty or incomplete after a failed pull, a stale
-- client cache, or a retry from another device. The previous implementation
-- deleted every profile missing from the payload, and the profile cleanup
-- trigger then removed all of that profile's data. Treat the payload as a set
-- of upserts. Deleting a profile goes through sync_delete_profile_data.
-------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_push_profiles(
    p_profiles jsonb,
    p_client_max_profiles integer
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
declare
    v_user_id uuid := get_sync_owner();
begin
    if p_client_max_profiles < 1 or p_client_max_profiles > 6 then
        raise exception 'Invalid client max profiles';
    end if;

    with incoming as (
        select
            row_number() over () as payload_order,
            (e->>'profile_index')::integer as profile_index,
            coalesce((e->>'name')::text, '') as name,
            coalesce((e->>'avatar_color_hex')::text, '#1E88E5') as avatar_color_hex,
            case when (e->>'profile_index')::integer = 1 then false
                 else coalesce((e->>'uses_primary_addons')::boolean, false)
            end as uses_primary_addons,
            case when (e->>'profile_index')::integer = 1 then false
                 else coalesce((e->>'uses_primary_plugins')::boolean, false)
            end as uses_primary_plugins,
            nullif(trim(coalesce(e->>'avatar_id', '')), '') as avatar_id,
            e ? 'avatar_url' as avatar_url_provided,
            nullif(trim(coalesce(e->>'avatar_url', '')), '') as avatar_url
        from jsonb_array_elements(coalesce(p_profiles, '[]'::jsonb)) as e
    ),
    validated as (
        select distinct on (profile_index) *
        from incoming
        where profile_index between 1 and 6
        order by profile_index, payload_order desc
    )
    insert into public.profiles (
        user_id,
        profile_index,
        profile_id,
        name,
        avatar_color_hex,
        uses_primary_addons,
        uses_primary_plugins,
        avatar_id,
        avatar_url,
        pin_enabled,
        pin_hash,
        pin_updated_at,
        failed_pin_attempts,
        pin_locked_until
    )
    select
        v_user_id,
        v.profile_index,
        v.profile_index,
        v.name,
        v.avatar_color_hex,
        v.uses_primary_addons,
        v.uses_primary_plugins,
        case when v.avatar_url is not null then null else v.avatar_id end,
        v.avatar_url,
        false,
        null,
        null,
        0,
        null
    from validated v
    on conflict (user_id, profile_index)
    do update set
        profile_id = excluded.profile_id,
        name = excluded.name,
        avatar_color_hex = excluded.avatar_color_hex,
        uses_primary_addons = excluded.uses_primary_addons,
        uses_primary_plugins = excluded.uses_primary_plugins,
        avatar_url = case
            when excluded.avatar_url is not null then excluded.avatar_url
            when exists (
                select 1
                from validated v
                where v.profile_index = excluded.profile_index
                  and v.avatar_url_provided
            ) then null
            else profiles.avatar_url
        end,
        avatar_id = case
            when excluded.avatar_url is not null then null
            when exists (
                select 1
                from validated v
                where v.profile_index = excluded.profile_index
                  and v.avatar_url_provided
            ) then excluded.avatar_id
            else coalesce(excluded.avatar_id, profiles.avatar_id)
        end,
        updated_at = now();
end;
$function$;

COMMENT ON FUNCTION public.sync_push_profiles(jsonb, integer) IS
    'Upserts supplied profiles without deleting omitted profiles. Use sync_delete_profile_data(integer) for explicit deletion.';

-------------------------------------------------------------------------------
-- Report settings conflicts as HTTP 409.
--
-- SQLSTATE 40001 (serialization_failure) makes PostgREST retry the whole
-- transaction, so a stale dashboard save retried forever and held pool
-- connections. PT409 returns the same message as HTTP 409 and is not retried.
-------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_push_profile_settings_blob_guarded(
    p_profile_id integer,
    p_settings_json jsonb,
    p_platform text,
    p_expected_updated_at timestamptz
)
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
    v_user_id uuid := public.get_sync_owner();
    v_current_updated_at timestamptz;
    v_saved_updated_at timestamptz;
BEGIN
    IF p_profile_id < 1 OR p_profile_id > 6 THEN
        RAISE EXCEPTION 'Invalid profile id' USING ERRCODE = '22023';
    END IF;

    SELECT settings.updated_at
    INTO v_current_updated_at
    FROM public.profile_settings_blobs AS settings
    WHERE settings.user_id = v_user_id
      AND settings.profile_id = p_profile_id
      AND settings.platform = p_platform
    FOR UPDATE;

    IF FOUND THEN
        IF p_expected_updated_at IS NULL
           OR v_current_updated_at IS DISTINCT FROM p_expected_updated_at THEN
            RAISE EXCEPTION 'Settings changed on another device. Reload and try again.'
                USING ERRCODE = 'PT409';
        END IF;
    ELSIF p_expected_updated_at IS NOT NULL THEN
        RAISE EXCEPTION 'Settings changed on another device. Reload and try again.'
            USING ERRCODE = 'PT409';
    END IF;

    PERFORM public.sync_push_profile_settings_blob(
        p_profile_id,
        p_settings_json,
        p_platform
    );

    SELECT settings.updated_at
    INTO v_saved_updated_at
    FROM public.profile_settings_blobs AS settings
    WHERE settings.user_id = v_user_id
      AND settings.profile_id = p_profile_id
      AND settings.platform = p_platform;

    RETURN v_saved_updated_at;
END;
$$;

-------------------------------------------------------------------------------
-- Ignore stale watch-progress pushes.
--
-- A client with an old cache must not move progress backwards, resurrect
-- progress that another device removed, or reopen an item that was marked
-- watched after the pushed position was recorded.
-------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_push_watch_progress(p_entries jsonb, p_profile_id integer DEFAULT 1)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
declare
  v_uid uuid := (select auth.uid());
  v_owner uuid;
  v_headers jsonb := coalesce(nullif(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  v_min_position_delta_ms constant bigint := 15000;
  v_min_progress_update_interval_ms constant bigint := 30000;
  v_min_watched_update_interval_ms constant bigint := 60000;
  v_incoming_count integer := 0;
  v_normalized_count integer := 0;
  v_inserted_progress_count integer := 0;
  v_updated_progress_count integer := 0;
  v_inserted_watched_count integer := 0;
  v_updated_watched_count integer := 0;
  v_inserted_watched_event_count integer := 0;
  v_payload_hash text;
begin
  set local statement_timeout = '30s';

  v_owner := public.get_sync_owner();

  with normalized as (
    select
      incoming.content_id,
      incoming.content_type,
      incoming.video_id,
      incoming.season,
      incoming.episode,
      incoming.position,
      incoming.duration,
      incoming.last_watched,
      coalesce(
        nullif(incoming.payload_progress_key, ''),
        case
          when incoming.season is not null and incoming.episode is not null
            then incoming.content_id || '_s' || incoming.season || 'e' || incoming.episode
          else incoming.content_id
        end
      ) as progress_key
    from (
      select
        (e->>'content_id')::text as content_id,
        coalesce((e->>'content_type')::text, '') as content_type,
        coalesce((e->>'video_id')::text, '') as video_id,
        nullif(e->>'season', '')::integer as season,
        nullif(e->>'episode', '')::integer as episode,
        coalesce(nullif(e->>'position', '')::bigint, 0) as position,
        coalesce(nullif(e->>'duration', '')::bigint, 0) as duration,
        coalesce(nullif(e->>'last_watched', '')::bigint, 0) as last_watched,
        nullif((e->>'progress_key')::text, '') as payload_progress_key
      from jsonb_array_elements(coalesce(p_entries, '[]'::jsonb)) as e
      where coalesce((e->>'content_id')::text, '') <> ''
    ) incoming
  ), dedup as (
    select distinct on (progress_key)
      content_id,
      content_type,
      video_id,
      season,
      episode,
      position,
      duration,
      last_watched,
      progress_key
    from normalized
    where coalesce(progress_key, '') <> ''
    order by progress_key, last_watched desc
  ), dedup_count as (
    select count(*)::integer as count from dedup
  ), eligible as (
    select d.*
    from dedup d
    cross join lateral (
      select case
        when d.content_id in ('tmdb', 'kitsu')
          and d.content_type = 'movie'
          and d.video_id ~ '^\d+$'
          then d.content_id || ':' || d.video_id
        else d.content_id
      end as content_id
    ) identity
    cross join lateral (
      select case
        when d.season is not null and d.episode is not null
          then identity.content_id || '_s' || d.season || 'e' || d.episode
        else identity.content_id
      end as progress_key
    ) canonical
    left join public.watch_progress current_progress
      on current_progress.user_id = v_owner
      and current_progress.profile_id = p_profile_id
      and current_progress.progress_key = canonical.progress_key
    where (
      current_progress.progress_key is null
      or d.last_watched >= current_progress.last_watched
    )
      and (
        (d.duration > 0 and d.position >= d.duration * 0.9)
        or not exists (
          select 1
          from public.watched_items watched
          where watched.user_id = v_owner
            and watched.profile_id = p_profile_id
            and watched.content_id = identity.content_id
            and coalesce(watched.season, -1) = coalesce(d.season, -1)
            and coalesce(watched.episode, -1) = coalesce(d.episode, -1)
            and watched.watched_at >= d.last_watched
        )
      )
      and case
        when current_progress.progress_key is not null then true
        else not exists (
          select 1
          from public.watch_progress_events event
          where event.user_id = v_owner
            and event.profile_id = p_profile_id
            and event.progress_key = canonical.progress_key
            and event.operation = 'delete'
            and event.created_at >= to_timestamp(d.last_watched / 1000.0)
        )
      end
  ), inserted_progress as (
    insert into public.watch_progress (
      user_id,
      content_id,
      content_type,
      video_id,
      season,
      episode,
      position,
      duration,
      last_watched,
      progress_key,
      profile_id
    )
    select
      v_owner,
      d.content_id,
      d.content_type,
      d.video_id,
      d.season,
      d.episode,
      d.position,
      d.duration,
      d.last_watched,
      d.progress_key,
      p_profile_id
    from eligible d
    on conflict (user_id, profile_id, progress_key) do nothing
    returning 1
  ), updated_progress as (
    update public.watch_progress wp
    set
      content_id = d.content_id,
      content_type = d.content_type,
      video_id = d.video_id,
      season = d.season,
      episode = d.episode,
      position = d.position,
      duration = d.duration,
      last_watched = d.last_watched
    from eligible d
    where wp.user_id = v_owner
      and wp.profile_id = p_profile_id
      and wp.progress_key = d.progress_key
      and d.last_watched >= wp.last_watched
      and (
        wp.content_id is distinct from d.content_id
        or wp.content_type is distinct from d.content_type
        or wp.video_id is distinct from d.video_id
        or wp.season is distinct from d.season
        or wp.episode is distinct from d.episode
        or wp.duration is distinct from d.duration
        or (
          (
            wp.position is distinct from d.position
            or wp.last_watched is distinct from d.last_watched
          )
          and (
            abs(wp.position - d.position) >= v_min_position_delta_ms
            or d.last_watched >= wp.last_watched + v_min_progress_update_interval_ms
            or (
              d.duration >= 60000
              and d.position >= (d.duration * 0.9)
              and not (
                wp.duration >= 60000
                and wp.position >= (wp.duration * 0.9)
              )
            )
          )
        )
      )
    returning 1
  ), completed as (
    select distinct on (content_id, coalesce(season, -1), coalesce(episode, -1))
      content_id,
      case
        when coalesce(nullif(content_type, ''), '') <> '' then content_type
        when season is not null and episode is not null then 'series'
        else 'movie'
      end as content_type,
      season,
      episode,
      case
        when last_watched between 946684800000
          and (extract(epoch from (now() + interval '1 day')) * 1000)::bigint
          then last_watched
        else (extract(epoch from now()) * 1000)::bigint
      end as watched_at
    from eligible
    where duration >= 60000
      and position >= (duration * 0.9)
    order by content_id, coalesce(season, -1), coalesce(episode, -1), last_watched desc
  ), inserted_watched as (
    insert into public.watched_items (
      user_id,
      content_id,
      content_type,
      title,
      season,
      episode,
      watched_at,
      profile_id
    )
    select
      v_owner,
      c.content_id,
      c.content_type,
      '',
      c.season,
      c.episode,
      c.watched_at,
      p_profile_id
    from completed c
    on conflict (user_id, content_id, coalesce(season, -1), coalesce(episode, -1), profile_id) do nothing
    returning
      user_id,
      profile_id,
      content_id,
      content_type,
      title,
      season,
      episode,
      watched_at
  ), updated_watched as (
    update public.watched_items wi
    set
      content_type = c.content_type,
      watched_at = greatest(wi.watched_at, c.watched_at)
    from completed c
    where wi.user_id = v_owner
      and wi.profile_id = p_profile_id
      and wi.content_id = c.content_id
      and coalesce(wi.season, -1) = coalesce(c.season, -1)
      and coalesce(wi.episode, -1) = coalesce(c.episode, -1)
      and (
        wi.content_type is distinct from c.content_type
        or c.watched_at >= wi.watched_at + v_min_watched_update_interval_ms
      )
    returning
      wi.user_id,
      wi.profile_id,
      wi.content_id,
      wi.content_type,
      wi.title,
      wi.season,
      wi.episode,
      wi.watched_at
  ), watched_changes as (
    select * from inserted_watched
    union all
    select * from updated_watched
  ), inserted_watched_events as (
    insert into public.watched_item_events (
      user_id,
      profile_id,
      operation,
      content_id,
      content_type,
      title,
      season,
      episode,
      watched_at
    )
    select
      w.user_id,
      w.profile_id,
      'upsert',
      w.content_id,
      w.content_type,
      w.title,
      w.season,
      w.episode,
      w.watched_at
    from watched_changes w
    returning 1
  )
  select
    (select count from dedup_count),
    (select count(*)::integer from inserted_progress),
    (select count(*)::integer from updated_progress),
    (select count(*)::integer from inserted_watched),
    (select count(*)::integer from updated_watched),
    (select count(*)::integer from inserted_watched_events)
  into
    v_normalized_count,
    v_inserted_progress_count,
    v_updated_progress_count,
    v_inserted_watched_count,
    v_updated_watched_count,
    v_inserted_watched_event_count;
end;
$function$;

-------------------------------------------------------------------------------
-- Sync library title logos.
-------------------------------------------------------------------------------
ALTER TABLE public.library_items ADD COLUMN IF NOT EXISTS logo text;
ALTER TABLE public.library_item_events ADD COLUMN IF NOT EXISTS logo text;

CREATE OR REPLACE FUNCTION public.record_library_item_delta_event()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
begin
    if tg_op = 'DELETE' then
        if not exists (
            select 1
            from auth.users
            where id = old.user_id
        ) then
            return old;
        end if;

        insert into public.library_item_events (
            user_id,
            profile_id,
            operation,
            content_id,
            content_type,
            name,
            poster,
            poster_shape,
            background,
            logo,
            description,
            release_info,
            imdb_rating,
            genres,
            addon_base_url,
            added_at
        ) values (
            old.user_id,
            old.profile_id,
            'delete',
            old.content_id,
            old.content_type,
            coalesce(old.name, ''),
            old.poster,
            coalesce(old.poster_shape, 'POSTER'),
            old.background,
            old.logo,
            old.description,
            old.release_info,
            old.imdb_rating,
            coalesce(old.genres, '{}'::text[]),
            old.addon_base_url,
            coalesce(old.added_at, 0)
        );
        return old;
    end if;

    insert into public.library_item_events (
        user_id,
        profile_id,
        operation,
        content_id,
        content_type,
        name,
        poster,
        poster_shape,
        background,
        logo,
        description,
        release_info,
        imdb_rating,
        genres,
        addon_base_url,
        added_at
    ) values (
        new.user_id,
        new.profile_id,
        'upsert',
        new.content_id,
        new.content_type,
        coalesce(new.name, ''),
        new.poster,
        coalesce(new.poster_shape, 'POSTER'),
        new.background,
        new.logo,
        new.description,
        new.release_info,
        new.imdb_rating,
        coalesce(new.genres, '{}'::text[]),
        new.addon_base_url,
        coalesce(new.added_at, 0)
    );
    return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.sync_push_library(p_items jsonb, p_profile_id integer DEFAULT 1)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
DECLARE v_user_id uuid := get_sync_owner();
BEGIN
    INSERT INTO library_items (
        user_id, content_id, content_type, name, poster, poster_shape,
        background, logo, description, release_info, imdb_rating, genres,
        addon_base_url, added_at, profile_id
    )
    SELECT
        v_user_id,
        (e->>'content_id')::text,
        (e->>'content_type')::text,
        COALESCE((e->>'name')::text, ''),
        (e->>'poster')::text,
        COALESCE((e->>'poster_shape')::text, 'POSTER'),
        (e->>'background')::text,
        NULLIF(BTRIM(e->>'logo'), ''),
        (e->>'description')::text,
        (e->>'release_info')::text,
        (e->>'imdb_rating')::real,
        COALESCE(ARRAY(SELECT jsonb_array_elements_text(e->'genres')), '{}'::text[]),
        (e->>'addon_base_url')::text,
        COALESCE((e->>'added_at')::bigint, 0),
        p_profile_id
    FROM jsonb_array_elements(p_items) AS e
    ON CONFLICT ON CONSTRAINT library_items_user_id_content_id_content_type_profile_id_key
    DO UPDATE SET
        name           = EXCLUDED.name,
        poster         = EXCLUDED.poster,
        poster_shape   = EXCLUDED.poster_shape,
        background     = EXCLUDED.background,
        logo           = COALESCE(EXCLUDED.logo, library_items.logo),
        description    = EXCLUDED.description,
        release_info   = EXCLUDED.release_info,
        imdb_rating    = EXCLUDED.imdb_rating,
        genres         = EXCLUDED.genres,
        addon_base_url = EXCLUDED.addon_base_url,
        added_at       = EXCLUDED.added_at
    WHERE library_items.name IS DISTINCT FROM EXCLUDED.name
       OR library_items.poster IS DISTINCT FROM EXCLUDED.poster
       OR library_items.poster_shape IS DISTINCT FROM EXCLUDED.poster_shape
       OR library_items.background IS DISTINCT FROM EXCLUDED.background
       OR library_items.logo IS DISTINCT FROM COALESCE(EXCLUDED.logo, library_items.logo)
       OR library_items.description IS DISTINCT FROM EXCLUDED.description
       OR library_items.release_info IS DISTINCT FROM EXCLUDED.release_info
       OR library_items.imdb_rating IS DISTINCT FROM EXCLUDED.imdb_rating
       OR library_items.genres IS DISTINCT FROM EXCLUDED.genres
       OR library_items.addon_base_url IS DISTINCT FROM EXCLUDED.addon_base_url
       OR library_items.added_at IS DISTINCT FROM EXCLUDED.added_at;

    DELETE FROM library_items li
    WHERE li.user_id    = v_user_id
      AND li.profile_id = p_profile_id
      AND NOT EXISTS (
          SELECT 1 FROM jsonb_array_elements(p_items) AS e
          WHERE (e->>'content_id')::text   = li.content_id
            AND (e->>'content_type')::text = li.content_type
      );
END;
$function$;

CREATE OR REPLACE FUNCTION public.sync_push_library_items(p_items jsonb, p_profile_id integer DEFAULT 1, p_origin_client_id text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
declare
    v_user_id uuid := public.get_sync_owner();
begin
    if p_profile_id is null or p_profile_id < 1 or p_profile_id > 6 then
        raise exception 'Invalid profile id';
    end if;

    perform public.sync_set_origin_client_id(p_origin_client_id);

    with normalized as (
        select
            e.ordinality,
            (e.item->>'content_id')::text as content_id,
            (e.item->>'content_type')::text as content_type,
            coalesce((e.item->>'name')::text, '') as name,
            (e.item->>'poster')::text as poster,
            coalesce((e.item->>'poster_shape')::text, 'POSTER') as poster_shape,
            (e.item->>'background')::text as background,
            nullif(btrim(e.item->>'logo'), '') as logo,
            (e.item->>'description')::text as description,
            (e.item->>'release_info')::text as release_info,
            nullif(e.item->>'imdb_rating', '')::real as imdb_rating,
            case
                when jsonb_typeof(e.item->'genres') = 'array'
                    then array(select jsonb_array_elements_text(e.item->'genres'))
                else '{}'::text[]
            end as genres,
            (e.item->>'addon_base_url')::text as addon_base_url,
            coalesce(nullif(e.item->>'added_at', '')::bigint, 0) as added_at
        from jsonb_array_elements(coalesce(p_items, '[]'::jsonb))
            with ordinality as e(item, ordinality)
        where btrim(coalesce(e.item->>'content_id', '')) <> ''
          and btrim(coalesce(e.item->>'content_type', '')) <> ''
    ), deduplicated as (
        select distinct on (content_id, content_type)
            content_id,
            content_type,
            name,
            poster,
            poster_shape,
            background,
            logo,
            description,
            release_info,
            imdb_rating,
            genres,
            addon_base_url,
            added_at
        from normalized
        order by content_id, content_type, ordinality desc
    )
    insert into public.library_items (
        user_id,
        profile_id,
        content_id,
        content_type,
        name,
        poster,
        poster_shape,
        background,
        logo,
        description,
        release_info,
        imdb_rating,
        genres,
        addon_base_url,
        added_at
    )
    select
        v_user_id,
        p_profile_id,
        d.content_id,
        d.content_type,
        d.name,
        d.poster,
        d.poster_shape,
        d.background,
        d.logo,
        d.description,
        d.release_info,
        d.imdb_rating,
        d.genres,
        d.addon_base_url,
        d.added_at
    from deduplicated d
    on conflict on constraint library_items_user_id_content_id_content_type_profile_id_key
    do update set
        name = excluded.name,
        poster = excluded.poster,
        poster_shape = excluded.poster_shape,
        background = excluded.background,
        logo = coalesce(excluded.logo, library_items.logo),
        description = excluded.description,
        release_info = excluded.release_info,
        imdb_rating = excluded.imdb_rating,
        genres = excluded.genres,
        addon_base_url = excluded.addon_base_url,
        added_at = excluded.added_at,
        updated_at = now()
    where library_items.name is distinct from excluded.name
       or library_items.poster is distinct from excluded.poster
       or library_items.poster_shape is distinct from excluded.poster_shape
       or library_items.background is distinct from excluded.background
       or library_items.logo is distinct from coalesce(excluded.logo, library_items.logo)
       or library_items.description is distinct from excluded.description
       or library_items.release_info is distinct from excluded.release_info
       or library_items.imdb_rating is distinct from excluded.imdb_rating
       or library_items.genres is distinct from excluded.genres
       or library_items.addon_base_url is distinct from excluded.addon_base_url
       or library_items.added_at is distinct from excluded.added_at;
end;
$function$;

-- The delta result gains a column, which CREATE OR REPLACE cannot change.
DROP FUNCTION IF EXISTS public.sync_pull_library_delta(integer, bigint, integer);

CREATE FUNCTION public.sync_pull_library_delta(
    p_profile_id integer DEFAULT 1,
    p_since_event_id bigint DEFAULT 0,
    p_limit integer DEFAULT 1000
)
RETURNS TABLE (
    event_id bigint,
    operation text,
    content_id text,
    content_type text,
    name text,
    poster text,
    poster_shape text,
    background text,
    description text,
    release_info text,
    imdb_rating real,
    genres text[],
    addon_base_url text,
    added_at bigint,
    logo text
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
    select
        e.event_id,
        e.operation,
        e.content_id,
        e.content_type,
        e.name,
        e.poster,
        e.poster_shape,
        e.background,
        e.description,
        e.release_info,
        e.imdb_rating,
        e.genres,
        e.addon_base_url,
        e.added_at,
        e.logo
    from public.library_item_events e
    where e.user_id = public.get_sync_owner()
      and e.profile_id = p_profile_id
      and e.event_id > greatest(coalesce(p_since_event_id, 0), 0)
    order by e.event_id asc
    limit least(greatest(coalesce(p_limit, 1000), 1), 1000);
$function$;

REVOKE ALL ON FUNCTION public.sync_pull_library_delta(integer, bigint, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_pull_library_delta(integer, bigint, integer) TO authenticated, service_role;

-------------------------------------------------------------------------------
-- Store TV subtitle colors in the integer format the TV app reads.
--
-- Other clients may write #RRGGBB or #AARRGGBB strings into TV settings.
-------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.normalize_tv_subtitle_colors(p_settings jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE STRICT
SET search_path = ''
AS $function$
DECLARE
    v_settings jsonb := p_settings;
    v_key text;
    v_entry jsonb;
    v_text text;
    v_color bigint;
BEGIN
    IF jsonb_typeof(p_settings #> '{features,player_settings}') IS DISTINCT FROM 'object' THEN
        RETURN p_settings;
    END IF;
    FOREACH v_key IN ARRAY ARRAY['subtitle_text_color', 'subtitle_background_color', 'subtitle_outline_color']
    LOOP
        v_entry := p_settings #> ARRAY['features', 'player_settings', v_key];
        IF v_entry->>'type' IS NULL THEN
            CONTINUE;
        END IF;
        IF v_entry->>'type' NOT IN ('int', 'string') THEN
            RAISE EXCEPTION 'Invalid TV subtitle color type for %', v_key USING ERRCODE = '22023';
        END IF;
        v_text := btrim(v_entry->>'value');
        IF v_text ~ '^#[0-9A-Fa-f]{8}$' THEN
            v_color := ('x' || substr(v_text, 2))::bit(32)::bigint;
        ELSIF v_text ~ '^#[0-9A-Fa-f]{6}$' THEN
            v_color := ('xFF' || substr(v_text, 2))::bit(32)::bigint;
        ELSIF v_text ~ '^-?[0-9]{1,10}$' THEN
            v_color := v_text::bigint;
        ELSE
            RAISE EXCEPTION 'Invalid TV subtitle color value for %', v_key USING ERRCODE = '22023';
        END IF;
        IF v_color < -2147483648 OR v_color > 4294967295 THEN
            RAISE EXCEPTION 'TV subtitle color out of range for %', v_key USING ERRCODE = '22023';
        END IF;
        IF v_color > 2147483647 THEN
            v_color := v_color - 4294967296;
        END IF;
        v_settings := jsonb_set(
            v_settings,
            ARRAY['features', 'player_settings', v_key],
            v_entry || jsonb_build_object('type', 'int', 'value', v_color::integer),
            false
        );
    END LOOP;
    RETURN v_settings;
END;
$function$;

CREATE OR REPLACE FUNCTION public.normalize_tv_profile_settings_colors()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
    NEW.settings_json := public.normalize_tv_subtitle_colors(NEW.settings_json);
    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.normalize_tv_subtitle_colors(jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.normalize_tv_profile_settings_colors() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS normalize_tv_subtitle_colors ON public.profile_settings_blobs;
CREATE TRIGGER normalize_tv_subtitle_colors
BEFORE INSERT OR UPDATE OF settings_json, platform ON public.profile_settings_blobs
FOR EACH ROW
WHEN (NEW.platform = 'tv')
EXECUTE FUNCTION public.normalize_tv_profile_settings_colors();

-------------------------------------------------------------------------------
-- Sync Jellyfin and Emby servers per profile.
-------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.media_servers (
    user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    profile_id integer NOT NULL,
    servers_json jsonb NOT NULL DEFAULT '[]'::jsonb,
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT media_servers_pkey PRIMARY KEY (user_id, profile_id),
    CONSTRAINT media_servers_profile_id_range CHECK (profile_id BETWEEN 1 AND 6),
    CONSTRAINT media_servers_servers_json_array CHECK (jsonb_typeof(servers_json) = 'array')
);

ALTER TABLE public.media_servers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can manage own media servers" ON public.media_servers;
CREATE POLICY "Users can manage own media servers"
ON public.media_servers
TO authenticated
USING ((SELECT auth.uid()) = user_id)
WITH CHECK ((SELECT auth.uid()) = user_id);

-- Server entries include access tokens. Clients use the RPCs below.
REVOKE ALL ON TABLE public.media_servers FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.sync_normalize_media_server(p_server jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $function$
declare
    v_field text;
    v_limit integer;
    v_value text;
    v_result jsonb := '{}'::jsonb;
    v_libraries jsonb := '[]'::jsonb;
    v_library jsonb;
    v_library_id text;
    v_library_ids text[] := array[]::text[];
begin
    if p_server is null or jsonb_typeof(p_server) <> 'object' then
        raise exception 'Invalid media server entry'
            using errcode = '22023';
    end if;

    for v_field, v_limit in
        select field, max_length
        from (values
            ('id', 64),
            ('provider_id', 32),
            ('name', 256),
            ('address', 2048),
            ('remote_server_id', 256),
            ('remote_user_id', 256),
            ('user_name', 256),
            ('token', 1024)
        ) as fields(field, max_length)
    loop
        if jsonb_typeof(p_server -> v_field) is distinct from 'string' then
            raise exception 'Invalid media server field: %', v_field
                using errcode = '22023';
        end if;
        v_value := btrim(p_server ->> v_field);
        if length(v_value) > v_limit or (v_value = '' and v_field <> 'name') then
            raise exception 'Invalid media server field: %', v_field
                using errcode = '22023';
        end if;
        v_result := v_result || jsonb_build_object(v_field, v_value);
    end loop;

    if v_result ->> 'provider_id' not in ('jellyfin', 'emby') then
        raise exception 'Unsupported media server provider: %', v_result ->> 'provider_id'
            using errcode = '22023';
    end if;

    if jsonb_typeof(p_server -> 'enabled') is distinct from 'boolean'
        or jsonb_typeof(p_server -> 'use_catalog_metadata') is distinct from 'boolean'
        or jsonb_typeof(p_server -> 'libraries') is distinct from 'array'
    then
        raise exception 'Invalid media server settings'
            using errcode = '22023';
    end if;

    if jsonb_array_length(p_server -> 'libraries') > 500 then
        raise exception 'Too many media server libraries'
            using errcode = '22023';
    end if;

    for v_library in
        select value
        from jsonb_array_elements(p_server -> 'libraries')
    loop
        if jsonb_typeof(v_library) <> 'object'
            or jsonb_typeof(v_library -> 'id') is distinct from 'string'
            or jsonb_typeof(v_library -> 'name') is distinct from 'string'
            or jsonb_typeof(v_library -> 'kind') is distinct from 'string'
            or jsonb_typeof(v_library -> 'selected') is distinct from 'boolean'
            or v_library ->> 'kind' not in ('movie', 'series', 'collection', 'mixed')
        then
            raise exception 'Invalid media server library'
                using errcode = '22023';
        end if;

        v_library_id := btrim(v_library ->> 'id');
        if v_library_id = ''
            or length(v_library_id) > 256
            or length(v_library ->> 'name') > 256
            or v_library_id = any(v_library_ids)
        then
            raise exception 'Invalid media server library'
                using errcode = '22023';
        end if;
        v_library_ids := array_append(v_library_ids, v_library_id);

        v_libraries := v_libraries || jsonb_build_array(jsonb_build_object(
            'id', v_library_id,
            'name', btrim(v_library ->> 'name'),
            'kind', v_library ->> 'kind',
            'selected', v_library -> 'selected'
        ));
    end loop;

    return v_result || jsonb_build_object(
        'libraries', v_libraries,
        'enabled', p_server -> 'enabled',
        'use_catalog_metadata', p_server -> 'use_catalog_metadata'
    ) || case
        when jsonb_typeof(p_server -> 'import_watch_state') = 'boolean'
            then jsonb_build_object('import_watch_state', p_server -> 'import_watch_state')
        else '{}'::jsonb
    end;
end;
$function$;

CREATE OR REPLACE FUNCTION public.sync_push_media_servers(
    p_profile_id integer,
    p_servers jsonb,
    p_origin_client_id text
)
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
declare
    v_user_id uuid := public.get_sync_owner();
    v_item jsonb;
    v_key text;
    v_keys text[] := array[]::text[];
    v_servers jsonb := '[]'::jsonb;
    v_updated_at timestamptz;
begin
    if p_profile_id < 1 or p_profile_id > 6 then
        raise exception 'Invalid profile id'
            using errcode = '22023';
    end if;

    if p_servers is null or jsonb_typeof(p_servers) <> 'array' then
        raise exception 'Media servers must be an array'
            using errcode = '22023';
    end if;

    if jsonb_array_length(p_servers) > 16 then
        raise exception 'Too many media servers'
            using errcode = '22023';
    end if;

    perform public.sync_set_origin_client_id(p_origin_client_id);

    for v_item in
        select value
        from jsonb_array_elements(p_servers)
    loop
        v_item := public.sync_normalize_media_server(v_item);
        v_key := (v_item ->> 'provider_id') || '|' || (v_item ->> 'remote_server_id') || '|' || (v_item ->> 'remote_user_id');
        if v_key = any(v_keys) then
            raise exception 'Duplicate media server'
                using errcode = '22023';
        end if;
        v_keys := array_append(v_keys, v_key);
        v_servers := v_servers || jsonb_build_array(v_item);
    end loop;

    insert into public.media_servers (user_id, profile_id, servers_json, updated_at)
    values (v_user_id, p_profile_id, v_servers, now())
    on conflict (user_id, profile_id)
    do update set
        servers_json = excluded.servers_json,
        updated_at = now()
    where public.media_servers.servers_json is distinct from excluded.servers_json
    returning public.media_servers.updated_at into v_updated_at;

    if v_updated_at is null then
        select ms.updated_at into v_updated_at
        from public.media_servers ms
        where ms.user_id = v_user_id
          and ms.profile_id = p_profile_id;
    end if;

    return v_updated_at;
end;
$function$;

CREATE OR REPLACE FUNCTION public.sync_pull_media_servers(p_profile_id integer)
RETURNS TABLE (servers_json jsonb, updated_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
declare
    v_user_id uuid := public.get_sync_owner();
begin
    if p_profile_id < 1 or p_profile_id > 6 then
        raise exception 'Invalid profile id'
            using errcode = '22023';
    end if;

    return query
    select ms.servers_json, ms.updated_at
    from public.media_servers ms
    where ms.user_id = v_user_id
      and ms.profile_id = p_profile_id;
end;
$function$;

REVOKE ALL ON FUNCTION public.sync_normalize_media_server(jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_push_media_servers(integer, jsonb, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.sync_pull_media_servers(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_push_media_servers(integer, jsonb, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.sync_pull_media_servers(integer) TO authenticated, service_role;

-- Remove a deleted profile's media servers together with its other data.
CREATE OR REPLACE FUNCTION public.delete_profile_scoped_data(
    p_user_id uuid,
    p_profile_id integer
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $function$
begin
    if p_user_id is null or p_profile_id is null then
        return;
    end if;

    -- Delete source rows before their delta-event rows. Source-row triggers may
    -- emit tombstones, which are removed by the event-table deletes below.
    delete from public.addons
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.plugins
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.collections
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.home_catalog_settings
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.media_servers
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.profile_settings_blobs
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.profile_tracker_settings
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.provider_credentials
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.user_tracker_tokens
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.watch_progress
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.library_items
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.watched_items
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.library_item_events
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.watch_progress_events
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.watched_item_events
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.sync_push_audit_logs
    where user_id = p_user_id and profile_id = p_profile_id;

    delete from public.user_activity_events
    where user_id = p_user_id and profile_id = p_profile_id;
end;
$function$;

-------------------------------------------------------------------------------
-- Device linking with short user codes.
--
-- A device shows a six-character code and polls with poll_tv_login_session as
-- before. A signed-in account looks up and approves the code.
-------------------------------------------------------------------------------
ALTER TABLE public.tv_login_sessions
    ADD COLUMN IF NOT EXISTS user_code text,
    ADD COLUMN IF NOT EXISTS device_type text;

CREATE UNIQUE INDEX IF NOT EXISTS idx_tv_login_sessions_pending_user_code
    ON public.tv_login_sessions (user_code)
    WHERE status = 'pending' AND user_code IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.device_login_code_attempts (
    id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    attempted_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_device_login_code_attempts_user_time
    ON public.device_login_code_attempts (user_id, attempted_at DESC);

ALTER TABLE public.device_login_code_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.device_login_code_attempts FROM PUBLIC, anon, authenticated;
REVOKE ALL ON SEQUENCE public.device_login_code_attempts_id_seq FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.normalize_device_login_user_code(p_code text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
    SELECT regexp_replace(upper(coalesce(p_code, '')), '[^A-Z0-9]', '', 'g');
$$;

CREATE OR REPLACE FUNCTION public.random_device_login_user_code()
RETURNS text
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
    v_alphabet CONSTANT TEXT := '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
    v_bytes BYTEA := extensions.gen_random_bytes(6);
    v_code TEXT := '';
    v_index INTEGER;
BEGIN
    FOR v_index IN 0..5 LOOP
        v_code := v_code || substr(
            v_alphabet,
            (get_byte(v_bytes, v_index) % length(v_alphabet)) + 1,
            1
        );
    END LOOP;

    RETURN v_code;
END;
$$;

CREATE OR REPLACE FUNCTION public.assert_device_login_code_attempt_allowed(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended(p_user_id::TEXT, 14873));

    DELETE FROM public.device_login_code_attempts
    WHERE user_id = p_user_id
      AND attempted_at < NOW() - INTERVAL '1 day';

    IF (
        SELECT count(*)
        FROM public.device_login_code_attempts
        WHERE user_id = p_user_id
          AND attempted_at >= NOW() - INTERVAL '5 minutes'
    ) >= 5 THEN
        RAISE EXCEPTION 'Too many device code attempts. Try again in five minutes.';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.start_device_login_session(
    p_device_nonce text,
    p_redirect_base_url text,
    p_device_name text DEFAULT NULL,
    p_device_type text DEFAULT 'device'
)
RETURNS TABLE (
    device_code text,
    user_code text,
    verification_uri text,
    verification_uri_complete text,
    expires_at timestamptz,
    poll_interval_seconds integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
    v_device_code TEXT;
    v_user_code TEXT;
    v_redirect_base_url TEXT;
    v_device_name TEXT;
    v_device_type TEXT;
    v_expires_at TIMESTAMPTZ;
    v_created BOOLEAN := false;
    v_attempt INTEGER;
BEGIN
    IF p_device_nonce IS NULL OR length(trim(p_device_nonce)) < 12 THEN
        RAISE EXCEPTION 'Invalid device nonce';
    END IF;

    v_redirect_base_url := rtrim(trim(coalesce(p_redirect_base_url, '')), '/');
    IF (
        v_redirect_base_url = ''
        OR (
            left(lower(v_redirect_base_url), 8) <> 'https://'
            AND left(lower(v_redirect_base_url), 7) <> 'http://'
        )
        OR position('/link' IN lower(v_redirect_base_url)) = 0
        OR position('?' IN v_redirect_base_url) > 0
        OR position('#' IN v_redirect_base_url) > 0
    ) THEN
        RAISE EXCEPTION 'Invalid device login redirect base URL';
    END IF;

    v_device_name := left(nullif(trim(p_device_name), ''), 120);
    v_device_type := left(coalesce(nullif(lower(trim(p_device_type)), ''), 'device'), 32);

    PERFORM public.expire_old_tv_login_sessions();

    IF (
        SELECT count(*)
        FROM public.tv_login_sessions
        WHERE created_at >= NOW() - INTERVAL '1 minute'
    ) > 200 THEN
        RAISE EXCEPTION 'Rate limit exceeded';
    END IF;

    v_expires_at := NOW() + INTERVAL '5 minutes';

    FOR v_attempt IN 1..10 LOOP
        v_device_code := public.random_tv_login_code();
        v_user_code := public.random_device_login_user_code();

        BEGIN
            INSERT INTO public.tv_login_sessions (
                code,
                user_code,
                device_nonce,
                device_name,
                device_type,
                status,
                expires_at,
                poll_interval_seconds
            )
            VALUES (
                v_device_code,
                v_user_code,
                trim(p_device_nonce),
                v_device_name,
                v_device_type,
                'pending',
                v_expires_at,
                3
            );

            v_created := true;
        EXCEPTION
            WHEN unique_violation THEN
                v_created := false;
        END;

        EXIT WHEN v_created;
    END LOOP;

    IF NOT v_created THEN
        RAISE EXCEPTION 'Unable to create a unique device login code';
    END IF;

    RETURN QUERY
    SELECT
        v_device_code,
        v_user_code,
        v_redirect_base_url,
        v_redirect_base_url || '?code=' || v_user_code,
        v_expires_at,
        3;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_device_login_session(p_user_code text)
RETURNS TABLE (
    success boolean,
    message text,
    user_code text,
    device_name text,
    device_type text,
    expires_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
    v_user_id UUID;
    v_user_code TEXT;
    v_device_name TEXT;
    v_device_type TEXT;
    v_expires_at TIMESTAMPTZ;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    PERFORM public.assert_device_login_code_attempt_allowed(v_user_id);
    PERFORM public.expire_old_tv_login_sessions();

    v_user_code := public.normalize_device_login_user_code(p_user_code);

    SELECT s.device_name, s.device_type, s.expires_at
    INTO v_device_name, v_device_type, v_expires_at
    FROM public.tv_login_sessions s
    WHERE s.user_code = v_user_code
      AND s.status = 'pending'
      AND s.expires_at > NOW()
    ORDER BY s.created_at DESC
    LIMIT 1;

    IF NOT FOUND THEN
        INSERT INTO public.device_login_code_attempts (user_id)
        VALUES (v_user_id);

        RETURN QUERY
        SELECT false, 'Invalid or expired device code'::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TIMESTAMPTZ;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT true, 'Device is ready to link'::TEXT, v_user_code, v_device_name, v_device_type, v_expires_at;
END;
$$;

CREATE OR REPLACE FUNCTION public.approve_device_login_session(p_user_code text)
RETURNS TABLE (
    success boolean,
    message text,
    device_name text,
    device_type text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
    v_user_id UUID;
    v_user_code TEXT;
    v_device_name TEXT;
    v_device_type TEXT;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    PERFORM public.assert_device_login_code_attempt_allowed(v_user_id);
    PERFORM public.expire_old_tv_login_sessions();

    v_user_code := public.normalize_device_login_user_code(p_user_code);

    UPDATE public.tv_login_sessions s
    SET
        status = 'approved',
        approved_user_id = v_user_id,
        approved_at = NOW()
    WHERE s.user_code = v_user_code
      AND s.status = 'pending'
      AND s.expires_at > NOW()
    RETURNING s.device_name, s.device_type
    INTO v_device_name, v_device_type;

    IF NOT FOUND THEN
        INSERT INTO public.device_login_code_attempts (user_id)
        VALUES (v_user_id);

        RETURN QUERY
        SELECT false, 'Invalid or expired device code'::TEXT, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;

    DELETE FROM public.device_login_code_attempts
    WHERE user_id = v_user_id;

    RETURN QUERY
    SELECT true, 'Device login approved'::TEXT, v_device_name, v_device_type;
END;
$$;

REVOKE ALL ON FUNCTION public.normalize_device_login_user_code(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.random_device_login_user_code() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.assert_device_login_code_attempt_allowed(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.start_device_login_session(text, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_device_login_session(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.approve_device_login_session(text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.start_device_login_session(text, text, text, text) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_device_login_session(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.approve_device_login_session(text) TO authenticated, service_role;

-- Existing PostgREST containers should expose the new RPCs immediately after
-- an upgrade, without requiring operators to restart the stack.
NOTIFY pgrst, 'reload schema';

INSERT INTO nuvio_migrations.schema_migrations (version)
VALUES ('00000000000011')
ON CONFLICT (version) DO NOTHING;

COMMIT;

-- >>>>>>>>>>>>>>>> ewowo_watch_party.sql
-- ============================================================================
-- ewowo: samen kijken (watch party) voor Supabase
--
-- Nuvio's self-host-pakket bevat de serverkant van "Party" niet. Dit bestand
-- voegt die toe, passend bij wat de app verwacht (core/party/PartyApi.kt,
-- PartyChannel.kt en PartyRepository.kt):
--   * RPC's watch_party_create / join / preview / heartbeat / update / leave /
--     end / set_host_only / remove_member / clock / enabled
--   * een privé realtime-kanaal per party ("watch-party:<id>") waar alleen
--     leden berichten op mogen ontvangen en versturen
--   * serverberichten op dat kanaal: member_joined, member_left, media,
--     control en ended
--
-- Uitvoeren: Supabase-dashboard > SQL Editor > dit hele bestand plakken > Run.
-- Opnieuw uitvoeren mag; alles gebruikt "if not exists" / "or replace".
-- ============================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------- tabellen --

create table if not exists public.watch_parties (
    id              uuid primary key default gen_random_uuid(),
    code            text not null,
    created_by      uuid not null references auth.users (id) on delete cascade,
    host_member_id  uuid,
    host_only       boolean not null default false,
    media           jsonb not null,
    playback        jsonb,
    max_members     integer not null default 8,   -- Nuvio gebruikt 3; voor familie wat ruimer
    created_at      timestamptz not null default now(),
    updated_at      timestamptz not null default now(),
    ended_at        timestamptz,
    ended_reason    text
);

-- Een code is uniek zolang de party loopt; na afloop mag hij opnieuw gebruikt worden.
create unique index if not exists watch_parties_active_code
    on public.watch_parties (code) where ended_at is null;

create table if not exists public.watch_party_members (
    id             uuid primary key default gen_random_uuid(),
    party_id       uuid not null references public.watch_parties (id) on delete cascade,
    user_id        uuid not null references auth.users (id) on delete cascade,
    device_id      text not null,
    profile_index  integer,
    display_name   text not null,
    avatar_url     text,
    avatar_color   text,
    joined_at      timestamptz not null default now(),
    last_seen_at   timestamptz not null default now(),
    left_at        timestamptz,
    removed        boolean not null default false
);

create index if not exists watch_party_members_party on public.watch_party_members (party_id) where left_at is null;
create index if not exists watch_party_members_user on public.watch_party_members (user_id, device_id) where left_at is null;

-- Alleen bereikbaar via de functies hieronder (security definer), nooit direct.
alter table public.watch_parties enable row level security;
alter table public.watch_party_members enable row level security;
revoke all on public.watch_parties from anon, authenticated;
revoke all on public.watch_party_members from anon, authenticated;

-- ---------------------------------------------------------------- hulpjes ---

create or replace function public._wp_now_ms()
returns bigint language sql volatile as $$
    select (extract(epoch from clock_timestamp()) * 1000)::bigint
$$;

create or replace function public._wp_topic(p_party_id uuid)
returns text language sql immutable as $$
    select 'watch-party:' || p_party_id::text
$$;

-- Bericht naar iedereen in de party (privé realtime-kanaal).
create or replace function public._wp_broadcast(p_party_id uuid, p_event text, p_payload jsonb)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
    perform realtime.send(p_payload, p_event, public._wp_topic(p_party_id), true);
exception when others then
    -- Realtime is "nice to have" voor dit bericht; de app haalt de stand ook op via heartbeat.
    raise warning 'watch party broadcast % mislukt: %', p_event, sqlerrm;
end $$;

create or replace function public._wp_member_json(m public.watch_party_members)
returns jsonb language sql immutable as $$
    select jsonb_strip_nulls(jsonb_build_object(
        'id', m.id,
        'display_name', m.display_name,
        'avatar_url', m.avatar_url,
        'avatar_color', m.avatar_color
    ))
$$;

create or replace function public._wp_snapshot(p_party_id uuid, p_member_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
begin
    select * into p from public.watch_parties where id = p_party_id;
    if not found then
        return jsonb_build_object('error', 'party_not_found');
    end if;
    if p.ended_at is not null then
        return jsonb_build_object('error', 'party_ended');
    end if;
    return jsonb_build_object(
        'party', jsonb_strip_nulls(jsonb_build_object(
            'id', p.id,
            'code', p.code,
            'host_member_id', p.host_member_id,
            'host_only', p.host_only,
            'media', p.media,
            'playback', p.playback,
            'max_members', p.max_members
        )),
        'members', coalesce((
            select jsonb_agg(public._wp_member_json(m) order by m.joined_at)
            from public.watch_party_members m
            where m.party_id = p.id and m.left_at is null
        ), '[]'::jsonb),
        'member_id', p_member_id,
        'server_time_ms', public._wp_now_ms()
    );
end $$;

-- Party beëindigen en iedereen laten weten waarom.
create or replace function public._wp_end(p_party_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
    update public.watch_parties
       set ended_at = now(), ended_reason = p_reason, updated_at = now()
     where id = p_party_id and ended_at is null;
    update public.watch_party_members
       set left_at = now()
     where party_id = p_party_id and left_at is null;
    perform public._wp_broadcast(p_party_id, 'ended', jsonb_build_object('reason', p_reason));
end $$;

-- Lid laat de party los (vrijwillig, verwijderd of verlopen) en geef zo nodig
-- de host-rol door aan het langst aanwezige lid. Leeg = party voorbij.
create or replace function public._wp_drop_member(p_member_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
    m public.watch_party_members;
    p public.watch_parties;
    next_host uuid;
begin
    update public.watch_party_members
       set left_at = now(), removed = (p_reason = 'removed')
     where id = p_member_id and left_at is null
    returning * into m;
    if not found then return; end if;

    select * into p from public.watch_parties where id = m.party_id for update;
    if p.ended_at is not null then return; end if;

    next_host := p.host_member_id;
    if p.host_member_id = m.id then
        select id into next_host
          from public.watch_party_members
         where party_id = p.id and left_at is null
         order by joined_at
         limit 1;
        if next_host is null then
            perform public._wp_end(p.id, 'empty');
            return;
        end if;
        update public.watch_parties set host_member_id = next_host, updated_at = now() where id = p.id;
    elsif not exists (select 1 from public.watch_party_members where party_id = p.id and left_at is null) then
        perform public._wp_end(p.id, 'empty');
        return;
    end if;

    perform public._wp_broadcast(p.id, 'member_left', jsonb_build_object(
        'member_id', m.id, 'reason', p_reason, 'host_member_id', next_host));
end $$;

-- Leden die al een tijd geen heartbeat stuurden (app: elke 2 minuten) opruimen.
create or replace function public._wp_cleanup(p_party_id uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
    stale uuid;
begin
    for stale in
        select id from public.watch_party_members
         where party_id = p_party_id and left_at is null
           and last_seen_at < now() - interval '6 minutes'
    loop
        perform public._wp_drop_member(stale, 'timeout');
    end loop;
end $$;

-- Het actieve lid voor deze gebruiker + dit apparaat.
create or replace function public._wp_current_member(p_party_id uuid, p_device_id text)
returns public.watch_party_members language sql stable security definer set search_path = public, pg_temp as $$
    select * from public.watch_party_members
     where party_id = p_party_id and user_id = auth.uid() and device_id = p_device_id and left_at is null
     order by joined_at desc
     limit 1
$$;

create or replace function public._wp_new_code()
returns text language plpgsql volatile as $$
declare
    alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';  -- = PARTY_CODE_ALPHABET in de app
    candidate text;
    i int;
begin
    loop
        candidate := '';
        for i in 1..6 loop
            candidate := candidate || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1);
        end loop;
        exit when not exists (select 1 from public.watch_parties where code = candidate and ended_at is null);
    end loop;
    return candidate;
end $$;

create or replace function public._wp_clean_text(p_value text, p_max int)
returns text language sql immutable as $$
    select nullif(left(btrim(coalesce(p_value, '')), p_max), '')
$$;

-- ------------------------------------------------------------- RPC's (app) --

create or replace function public.watch_party_enabled()
returns boolean language sql stable as $$ select true $$;

create or replace function public.watch_party_clock()
returns bigint language sql volatile as $$ select public._wp_now_ms() $$;

create or replace function public.watch_party_create(
    p_device_id text,
    p_display_name text,
    p_avatar_url text,
    p_avatar_color text,
    p_media jsonb,
    p_playback jsonb default null,
    p_profile_index integer default null
) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    uid uuid := auth.uid();
    new_party public.watch_parties;
    member_id uuid;
    old_member uuid;
begin
    if uid is null then return jsonb_build_object('error', 'unauthorized'); end if;
    if p_media is null or jsonb_typeof(p_media) <> 'object' then
        return jsonb_build_object('error', 'invalid_media');
    end if;
    if (select count(*) from public.watch_parties
         where created_by = uid and created_at > now() - interval '10 minutes') >= 10 then
        return jsonb_build_object('error', 'rate_limited');
    end if;

    -- Dit apparaat zit maar in één party tegelijk.
    for old_member in
        select id from public.watch_party_members
         where user_id = uid and device_id = p_device_id and left_at is null
    loop
        perform public._wp_drop_member(old_member, 'left');
    end loop;

    insert into public.watch_parties (code, created_by, media, playback)
    values (public._wp_new_code(), uid, p_media, p_playback)
    returning * into new_party;

    insert into public.watch_party_members (party_id, user_id, device_id, profile_index, display_name, avatar_url, avatar_color)
    values (new_party.id, uid, p_device_id, p_profile_index,
            coalesce(public._wp_clean_text(p_display_name, 40), 'ewowo'),
            public._wp_clean_text(p_avatar_url, 512),
            public._wp_clean_text(p_avatar_color, 7))
    returning id into member_id;

    update public.watch_parties set host_member_id = member_id where id = new_party.id;
    return public._wp_snapshot(new_party.id, member_id);
end $$;

create or replace function public.watch_party_join(
    p_code text,
    p_device_id text,
    p_display_name text,
    p_avatar_url text,
    p_avatar_color text,
    p_profile_index integer default null
) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    uid uuid := auth.uid();
    p public.watch_parties;
    existing public.watch_party_members;
    member_id uuid;
    old_member uuid;
begin
    if uid is null then return jsonb_build_object('error', 'unauthorized'); end if;

    select * into p from public.watch_parties
     where code = upper(btrim(p_code)) and ended_at is null
     for update;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;

    perform public._wp_cleanup(p.id);
    select * into p from public.watch_parties where id = p.id;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;

    if exists (select 1 from public.watch_party_members
                where party_id = p.id and user_id = uid and device_id = p_device_id and removed) then
        return jsonb_build_object('error', 'removed');
    end if;

    -- Opnieuw verbinden vanaf hetzelfde apparaat: zelfde lid houden.
    select * into existing from public._wp_current_member(p.id, p_device_id);
    if existing.id is not null then
        update public.watch_party_members
           set last_seen_at = now(),
               display_name = coalesce(public._wp_clean_text(p_display_name, 40), display_name),
               avatar_url = public._wp_clean_text(p_avatar_url, 512),
               avatar_color = public._wp_clean_text(p_avatar_color, 7),
               profile_index = coalesce(p_profile_index, profile_index)
         where id = existing.id;
        return public._wp_snapshot(p.id, existing.id);
    end if;

    if (select count(*) from public.watch_party_members where party_id = p.id and left_at is null) >= p.max_members then
        return jsonb_build_object('error', 'party_full');
    end if;

    for old_member in
        select id from public.watch_party_members
         where user_id = uid and device_id = p_device_id and left_at is null
    loop
        perform public._wp_drop_member(old_member, 'left');
    end loop;

    insert into public.watch_party_members (party_id, user_id, device_id, profile_index, display_name, avatar_url, avatar_color)
    values (p.id, uid, p_device_id, p_profile_index,
            coalesce(public._wp_clean_text(p_display_name, 40), 'ewowo'),
            public._wp_clean_text(p_avatar_url, 512),
            public._wp_clean_text(p_avatar_color, 7))
    returning id into member_id;

    perform public._wp_broadcast(p.id, 'member_joined', jsonb_build_object('member_id', member_id));
    return public._wp_snapshot(p.id, member_id);
end $$;

create or replace function public.watch_party_preview(p_code text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    host public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where code = upper(btrim(p_code)) and ended_at is null;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    perform public._wp_cleanup(p.id);
    select * into p from public.watch_parties where id = p.id;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_not_found'); end if;
    select * into host from public.watch_party_members where id = p.host_member_id;
    return jsonb_strip_nulls(jsonb_build_object(
        'media', p.media,
        'host', case when host.id is null then null else public._wp_member_json(host) end,
        'members', (select count(*) from public.watch_party_members where party_id = p.id and left_at is null),
        'max_members', p.max_members
    ));
end $$;

create or replace function public.watch_party_heartbeat(p_party_id uuid, p_device_id text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;

    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;

    update public.watch_party_members set last_seen_at = now() where id = me.id;
    perform public._wp_cleanup(p_party_id);
    return public._wp_snapshot(p_party_id, me.id);
end $$;

create or replace function public.watch_party_update(
    p_party_id uuid,
    p_device_id text,
    p_media jsonb default null,
    p_playback jsonb default null
) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
    is_host boolean;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id for update;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;

    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    is_host := (p.host_member_id = me.id);

    update public.watch_party_members set last_seen_at = now() where id = me.id;

    -- Alleen de host kiest wat er gekeken wordt.
    if p_media is not null and is_host and jsonb_typeof(p_media) = 'object' then
        update public.watch_parties
           set media = p_media, playback = coalesce(p_playback, playback), updated_at = now()
         where id = p.id;
        perform public._wp_broadcast(p.id, 'media', jsonb_build_object('media', p_media, 'playback', p_playback));
    elsif p_playback is not null and (is_host or not p.host_only) then
        -- Afspeelstand bewaren voor wie later instapt; live sync gaat via het realtime-kanaal.
        update public.watch_parties set playback = p_playback, updated_at = now() where id = p.id;
    end if;

    return public._wp_snapshot(p.id, me.id);
end $$;

create or replace function public.watch_party_leave(p_party_id uuid, p_device_id text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is not null then
        perform public._wp_drop_member(me.id, 'left');
    end if;
    return jsonb_build_object('ok', true);
end $$;

create or replace function public.watch_party_end(p_party_id uuid, p_device_id text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id for update;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('ok', true); end if;
    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    if p.host_member_id <> me.id then return jsonb_build_object('error', 'not_host'); end if;
    perform public._wp_end(p.id, 'host');
    return jsonb_build_object('ok', true);
end $$;

create or replace function public.watch_party_set_host_only(p_party_id uuid, p_device_id text, p_host_only boolean)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id for update;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;
    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    if p.host_member_id <> me.id then return jsonb_build_object('error', 'not_host'); end if;

    if p.host_only <> p_host_only then
        update public.watch_parties set host_only = p_host_only, updated_at = now() where id = p.id;
        perform public._wp_broadcast(p.id, 'control', jsonb_build_object('host_only', p_host_only));
    end if;
    return public._wp_snapshot(p.id, me.id);
end $$;

create or replace function public.watch_party_remove_member(p_party_id uuid, p_device_id text, p_member_id uuid)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;
    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    if p.host_member_id <> me.id then return jsonb_build_object('error', 'not_host'); end if;
    if p_member_id <> me.id and exists (
        select 1 from public.watch_party_members where id = p_member_id and party_id = p.id and left_at is null
    ) then
        perform public._wp_drop_member(p_member_id, 'removed');
    end if;
    return public._wp_snapshot(p.id, me.id);
end $$;

-- ----------------------------------------------------------- rechten --------

revoke all on function public._wp_now_ms() from public, anon, authenticated;
revoke all on function public._wp_topic(uuid) from public, anon, authenticated;
revoke all on function public._wp_broadcast(uuid, text, jsonb) from public, anon, authenticated;
revoke all on function public._wp_member_json(public.watch_party_members) from public, anon, authenticated;
revoke all on function public._wp_snapshot(uuid, uuid) from public, anon, authenticated;
revoke all on function public._wp_end(uuid, text) from public, anon, authenticated;
revoke all on function public._wp_drop_member(uuid, text) from public, anon, authenticated;
revoke all on function public._wp_cleanup(uuid) from public, anon, authenticated;
revoke all on function public._wp_current_member(uuid, text) from public, anon, authenticated;
revoke all on function public._wp_new_code() from public, anon, authenticated;
revoke all on function public._wp_clean_text(text, int) from public, anon, authenticated;

revoke all on function public.watch_party_create(text, text, text, text, jsonb, jsonb, integer) from public, anon;
revoke all on function public.watch_party_join(text, text, text, text, text, integer) from public, anon;
revoke all on function public.watch_party_preview(text) from public, anon;
revoke all on function public.watch_party_heartbeat(uuid, text) from public, anon;
revoke all on function public.watch_party_update(uuid, text, jsonb, jsonb) from public, anon;
revoke all on function public.watch_party_leave(uuid, text) from public, anon;
revoke all on function public.watch_party_end(uuid, text) from public, anon;
revoke all on function public.watch_party_set_host_only(uuid, text, boolean) from public, anon;
revoke all on function public.watch_party_remove_member(uuid, text, uuid) from public, anon;

grant execute on function public.watch_party_create(text, text, text, text, jsonb, jsonb, integer) to authenticated;
grant execute on function public.watch_party_join(text, text, text, text, text, integer) to authenticated;
grant execute on function public.watch_party_preview(text) to authenticated;
grant execute on function public.watch_party_heartbeat(uuid, text) to authenticated;
grant execute on function public.watch_party_update(uuid, text, jsonb, jsonb) to authenticated;
grant execute on function public.watch_party_leave(uuid, text) to authenticated;
grant execute on function public.watch_party_end(uuid, text) to authenticated;
grant execute on function public.watch_party_set_host_only(uuid, text, boolean) to authenticated;
grant execute on function public.watch_party_remove_member(uuid, text, uuid) to authenticated;
grant execute on function public.watch_party_enabled() to anon, authenticated;
grant execute on function public.watch_party_clock() to anon, authenticated;
-- _wp_now_ms wordt door watch_party_clock aangeroepen (geen security definer), dus die mag wel
grant execute on function public._wp_now_ms() to anon, authenticated;

-- ------------------------------------------- privé realtime-kanaal ----------
-- Alleen actieve leden van de party mogen op "watch-party:<id>" luisteren
-- (select) en berichten/presence versturen (insert).

create or replace function public._wp_can_use_topic(p_topic text)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
    select p_topic like 'watch-party:%'
       and exists (
           select 1
             from public.watch_party_members m
             join public.watch_parties p on p.id = m.party_id
            where m.party_id::text = substring(p_topic from 13)
              and m.user_id = auth.uid()
              and m.left_at is null
              and p.ended_at is null
       )
$$;
revoke all on function public._wp_can_use_topic(text) from public, anon;
grant execute on function public._wp_can_use_topic(text) to authenticated;

drop policy if exists "ewowo watch party: leden ontvangen" on realtime.messages;
create policy "ewowo watch party: leden ontvangen"
    on realtime.messages for select to authenticated
    using (public._wp_can_use_topic(realtime.topic()));

drop policy if exists "ewowo watch party: leden versturen" on realtime.messages;
create policy "ewowo watch party: leden versturen"
    on realtime.messages for insert to authenticated
    with check (public._wp_can_use_topic(realtime.topic()));

-- PostgREST de nieuwe functies laten zien
notify pgrst, 'reload schema';

-- >>>>>>>>>>>>>>>> ewowo_watch_party_chat.sql
-- ============================================================================
-- ewowo: chat en "tweede scherm" voor samen kijken (nodig voor de Windows-versie)
--
-- Vult ewowo_watch_party.sql aan met:
--   * watch_party_send_message / watch_party_list_messages (groepschat)
--   * watch_party_link_profile (een tweede apparaat van hetzelfde profiel,
--     bv. je laptop naast de TV, koppelt aan jouw plek in de groep)
--
-- Uitvoeren NA ewowo_watch_party.sql. Opnieuw uitvoeren mag.
-- ============================================================================

create table if not exists public.watch_party_messages (
    id          bigint generated always as identity primary key,
    party_id    uuid not null references public.watch_parties (id) on delete cascade,
    member_id   uuid not null references public.watch_party_members (id) on delete cascade,
    body        text not null,
    client_id   text,
    sent_at     timestamptz not null default now()
);
create index if not exists watch_party_messages_party on public.watch_party_messages (party_id, id);
create unique index if not exists watch_party_messages_client on public.watch_party_messages (member_id, client_id) where client_id is not null;

alter table public.watch_party_messages enable row level security;
revoke all on public.watch_party_messages from anon, authenticated;

-- Het lid waarmee deze gebruiker praat: eerst het lid op dit apparaat,
-- anders (tweede scherm) het laatst actieve lid van deze gebruiker in de groep.
create or replace function public._wp_chat_member(p_party_id uuid, p_device_id text)
returns public.watch_party_members language sql stable security definer set search_path = public, pg_temp as $$
    select * from public.watch_party_members
     where party_id = p_party_id and user_id = auth.uid() and left_at is null
     order by (device_id = p_device_id) desc, last_seen_at desc
     limit 1
$$;

create or replace function public._wp_message_json(msg public.watch_party_messages, m public.watch_party_members, p_mine boolean)
returns jsonb language sql immutable as $$
    select jsonb_strip_nulls(jsonb_build_object(
        'id', msg.id,
        'member_id', msg.member_id,
        'name', m.display_name,
        'avatar_url', m.avatar_url,
        'avatar_color', m.avatar_color,
        'body', msg.body,
        'client_id', msg.client_id,
        'sent_at', (extract(epoch from msg.sent_at) * 1000)::bigint,
        'mine', p_mine
    ))
$$;

create or replace function public.watch_party_send_message(p_party_id uuid, p_device_id text, p_body text, p_client_id text default null)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
    msg public.watch_party_messages;
    clean text := left(btrim(coalesce(p_body, '')), 1000);
    client text := left(nullif(btrim(coalesce(p_client_id, '')), ''), 64);
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;
    select * into me from public._wp_chat_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    if clean = '' then return jsonb_build_object('error', 'empty'); end if;

    -- Zelfde bericht opnieuw verstuurd (bv. na een netwerkfout): niet dubbel opslaan.
    if client is not null then
        select * into msg from public.watch_party_messages where member_id = me.id and client_id = client;
        if found then
            return jsonb_build_object('message', public._wp_message_json(msg, me, true));
        end if;
    end if;

    if (select count(*) from public.watch_party_messages
         where member_id = me.id and sent_at > now() - interval '10 seconds') >= 10 then
        return jsonb_build_object('error', 'rate_limited');
    end if;

    insert into public.watch_party_messages (party_id, member_id, body, client_id)
    values (p.id, me.id, clean, client)
    returning * into msg;

    perform public._wp_broadcast(p.id, 'chat', public._wp_message_json(msg, me, false));
    return jsonb_build_object('message', public._wp_message_json(msg, me, true));
end $$;

create or replace function public.watch_party_list_messages(p_party_id uuid, p_device_id text, p_after bigint default null)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    if not exists (select 1 from public.watch_parties where id = p_party_id and ended_at is null) then
        return jsonb_build_object('error', 'party_ended');
    end if;
    select * into me from public._wp_chat_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;

    return jsonb_build_object('messages', coalesce((
        select jsonb_agg(item order by item_id)
          from (
            select msg.id as item_id,
                   public._wp_message_json(msg, m, m.user_id = auth.uid()) as item
              from public.watch_party_messages msg
              join public.watch_party_members m on m.id = msg.member_id
             where msg.party_id = p_party_id
               and (p_after is null or msg.id > p_after)
             order by msg.id desc
             limit 100
          ) latest
    ), '[]'::jsonb));
end $$;

-- Tweede scherm: zoek de plek van dit profiel in een lopende groep (op een ander apparaat).
create or replace function public.watch_party_link_profile(p_device_id text, p_profile_index integer, p_member_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    seat public.watch_party_members;
    p public.watch_parties;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;

    if p_member_id is not null then
        select * into seat from public.watch_party_members
         where id = p_member_id and user_id = auth.uid();
        if not found then return jsonb_build_object('error', 'not_member'); end if;
        select * into p from public.watch_parties where id = seat.party_id;
        if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;
        if seat.left_at is not null then return jsonb_build_object('error', 'not_member'); end if;
    else
        select m.* into seat
          from public.watch_party_members m
          join public.watch_parties wp on wp.id = m.party_id
         where m.user_id = auth.uid()
           and m.profile_index = p_profile_index
           and m.device_id <> p_device_id
           and m.left_at is null
           and wp.ended_at is null
           and m.last_seen_at > now() - interval '6 minutes'
         order by m.last_seen_at desc
         limit 1;
        if seat.id is null then return jsonb_build_object('error', 'party_not_found'); end if;
    end if;

    return public._wp_snapshot(seat.party_id, seat.id);
end $$;

revoke all on function public._wp_chat_member(uuid, text) from public, anon, authenticated;
revoke all on function public._wp_message_json(public.watch_party_messages, public.watch_party_members, boolean) from public, anon, authenticated;
revoke all on function public.watch_party_send_message(uuid, text, text, text) from public, anon;
revoke all on function public.watch_party_list_messages(uuid, text, bigint) from public, anon;
revoke all on function public.watch_party_link_profile(text, integer, uuid) from public, anon;
grant execute on function public.watch_party_send_message(uuid, text, text, text) to authenticated;
grant execute on function public.watch_party_list_messages(uuid, text, bigint) to authenticated;
grant execute on function public.watch_party_link_profile(text, integer, uuid) to authenticated;

notify pgrst, 'reload schema';
