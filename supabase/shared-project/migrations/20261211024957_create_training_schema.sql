-- Add the isolated training objects to the shared Lost Plate Apps database.
set local check_function_bodies=false;
create schema training_private;
revoke all on schema training_private from public;

CREATE SCHEMA training;

CREATE FUNCTION training_private.current_app_user_id() RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO 'training', 'training_private', 'pg_temp'
    AS $$
  select au.user_id
  from training.app_users au
  where au.auth_user_id = auth.uid()
    and au.is_active = true
  limit 1
$$;

CREATE FUNCTION training_private.current_staging_app_user_id() RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO 'training', 'training_private', 'pg_temp'
    AS $$
  select au.user_id
  from training.app_users_staging au
  where au.auth_user_id = auth.uid()
    and au.is_active = true
  limit 1
$$;

CREATE FUNCTION training_private.normalize_scoped_session_key(raw_key text, scoped_user_id text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'training_private'
    AS $$
  SELECT CASE
    WHEN raw_key IS NULL OR btrim(raw_key) = '' THEN NULL
    ELSE COALESCE(NULLIF(btrim(scoped_user_id), ''), 'brian') || '::' || regexp_replace(btrim(raw_key), '^[^:]+::', '')
  END
$$;

CREATE FUNCTION training_private.normalize_session_record_program_session_key() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'training_private'
    AS $$
BEGIN
  NEW.user_id := COALESCE(NULLIF(btrim(NEW.user_id), ''), 'brian');
  NEW.program_session_key := training_private.normalize_scoped_session_key(NEW.program_session_key, NEW.user_id);
  RETURN NEW;
END
$$;

CREATE FUNCTION training_private.phase3_touch_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'training_private', 'pg_temp'
    AS $$
begin
  new.updated_at = timezone('utc', now());
  return new;
end;
$$;

CREATE FUNCTION training_private.set_program_session_key() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'training_private'
    AS $$
BEGIN
  NEW.user_id := COALESCE(NULLIF(btrim(NEW.user_id), ''), 'brian');

  IF NEW.scheduled_date IS NULL OR NEW.day IS NULL OR btrim(NEW.day) = '' THEN
    NEW.session_key := NULL;
  ELSE
    NEW.session_key := training_private.normalize_scoped_session_key(NEW.scheduled_date::text || '_' || btrim(NEW.day), NEW.user_id);
  END IF;

  RETURN NEW;
END
$$;

CREATE FUNCTION training_private.update_exercise_months_used() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'training', 'training_private', 'pg_temp'
    AS $$
begin
  if TG_OP = 'INSERT' then
    update training.exercises
    set months_used = array_append(months_used, NEW.month)
    where name = NEW.exercise
      and not (months_used @> array[NEW.month]);
  elsif TG_OP = 'DELETE' then
    update training.exercises e
    set months_used = (
      select coalesce(array_agg(distinct mp.month order by mp.month), '{}')
      from training.monthly_program mp
      where mp.exercise = e.name
    )
    where name = OLD.exercise;
  end if;
  return coalesce(NEW, OLD);
end;
$$;

CREATE FUNCTION training_private.enqueue_invitation_notification() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
declare
  webhook_secret text;
begin
  select decrypted_secret
    into webhook_secret
    from vault.decrypted_secrets
   where name = 'briq_invite_webhook_secret'
   limit 1;

  if webhook_secret is null then
    raise warning 'Briq invitation webhook secret is not configured';
    return new;
  end if;

  perform net.http_post(
    url := 'https://qqrnhowpzecmmibztgul.supabase.co/functions/v1/notify-invitation-request',
    body := jsonb_build_object(
      'type', 'INSERT',
      'schema', 'training',
      'table', 'invitation_requests',
      'record', to_jsonb(new),
      'old_record', null
    ),
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-invite-webhook-secret', webhook_secret
    ),
    timeout_milliseconds := 5000
  );

  update training.invitation_requests
     set notified_at = clock_timestamp()
   where id = new.id
     and notified_at is null;

  return new;
exception
  when others then
    raise warning 'Could not queue Briq invitation notification (SQLSTATE %)', sqlstate;
    return new;
end;
$$;


SET LOCAL default_tablespace = '';

SET LOCAL default_table_access_method = heap;

CREATE TABLE training.app_users (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    auth_user_id uuid,
    user_id text NOT NULL,
    email text,
    display_name text,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL
);

COMMENT ON TABLE training.app_users IS 'Phase 3 auth mapping: production auth.users identities to app user_id ownership.';

CREATE TABLE training.app_users_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    auth_user_id uuid,
    user_id text NOT NULL,
    email text,
    display_name text,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL
);

COMMENT ON TABLE training.app_users_staging IS 'Phase 3 auth mapping: staging auth.users identities to app user_id ownership.';

CREATE TABLE training.exercises (
    name text NOT NULL,
    badge text NOT NULL,
    unit text DEFAULT 'kg'::text NOT NULL,
    rep_type text DEFAULT 'reps'::text NOT NULL,
    description text,
    photos jsonb DEFAULT '[]'::jsonb,
    months_used integer[] DEFAULT '{}'::integer[],
    created_at timestamp with time zone DEFAULT now(),
    anchor_group text,
    CONSTRAINT exercises_badge_check CHECK ((badge = ANY (ARRAY['anchor'::text, 'upper'::text, 'lower'::text, 'core'::text, 'cardio'::text]))),
    CONSTRAINT exercises_rep_type_check CHECK ((rep_type = ANY (ARRAY['reps'::text, 'sec'::text, 'min'::text, 'km'::text, 'info'::text])))
);

CREATE TABLE training.monthly_program (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    month integer NOT NULL,
    month_label text NOT NULL,
    status text DEFAULT 'current'::text NOT NULL,
    day text NOT NULL,
    order_index integer DEFAULT 0 NOT NULL,
    exercise text NOT NULL,
    sets integer,
    weight numeric,
    internal_notes text,
    week_type text DEFAULT 'normal'::text NOT NULL,
    superset_group text,
    session_label text,
    user_id text DEFAULT 'brian'::text NOT NULL,
    CONSTRAINT monthly_program_status_check CHECK ((status = ANY (ARRAY['current'::text, 'archived'::text]))),
    CONSTRAINT monthly_program_week_type_check CHECK ((week_type = ANY (ARRAY['normal'::text, 'deload'::text])))
);

CREATE VIEW training.monthly_program_full WITH (security_invoker='true') AS
 SELECT mp.id,
    mp.created_at,
    mp.month,
    mp.month_label,
    mp.status,
    mp.week_type,
    mp.day,
    mp.order_index,
    mp.exercise,
    e.badge,
    e.unit,
    e.rep_type,
    e.description,
    mp.superset_group,
    mp.weight,
    mp.sets,
    mp.session_label,
    mp.user_id
   FROM (training.monthly_program mp
     LEFT JOIN training.exercises e ON ((e.name = mp.exercise)));

CREATE TABLE training.monthly_program_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    month integer NOT NULL,
    month_label text NOT NULL,
    status text DEFAULT 'current'::text NOT NULL,
    day text NOT NULL,
    order_index integer DEFAULT 0 NOT NULL,
    exercise text NOT NULL,
    sets integer,
    weight numeric,
    internal_notes text,
    week_type text DEFAULT 'normal'::text NOT NULL,
    superset_group text,
    session_label text,
    user_id text DEFAULT 'brian'::text NOT NULL,
    CONSTRAINT monthly_program_staging_status_check CHECK ((status = ANY (ARRAY['current'::text, 'archived'::text]))),
    CONSTRAINT monthly_program_staging_week_type_check CHECK ((week_type = ANY (ARRAY['normal'::text, 'deload'::text])))
);

CREATE VIEW training.monthly_program_staging_full WITH (security_invoker='true') AS
 SELECT mp.id,
    mp.created_at,
    mp.month,
    mp.month_label,
    mp.status,
    mp.week_type,
    mp.day,
    mp.order_index,
    mp.exercise,
    e.badge,
    e.unit,
    e.rep_type,
    e.description,
    mp.superset_group,
    mp.weight,
    mp.sets,
    mp.session_label,
    mp.user_id
   FROM (training.monthly_program_staging mp
     LEFT JOIN training.exercises e ON ((e.name = mp.exercise)));

CREATE TABLE training.program (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    week integer NOT NULL,
    day text NOT NULL,
    exercise text NOT NULL,
    sets integer,
    reps text,
    weight numeric,
    notes text,
    rest text,
    order_index integer DEFAULT 0,
    scheduled_date date,
    week_number integer,
    session_label text,
    session_key text,
    suggested_sets jsonb,
    coach_notes text,
    superset_group text,
    user_id text DEFAULT 'brian'::text NOT NULL
);

COMMENT ON COLUMN training.program.weight IS 'For non-protocol exercises: working weight. For protocol exercises: activation weight (use top_weight for top set).';

CREATE VIEW training.program_full WITH (security_invoker='true') AS
 SELECT p.id,
    p.created_at,
    p.week,
    p.week_number,
    p.day,
    p.session_label,
    p.scheduled_date,
    p.session_key,
    p.order_index,
    p.exercise,
    e.badge,
    e.unit,
    e.rep_type,
    e.description,
    p.sets,
    p.reps,
    p.rest,
    p.weight,
    p.suggested_sets,
    p.coach_notes,
    p.superset_group,
    p.user_id
   FROM (training.program p
     LEFT JOIN training.exercises e ON ((e.name = p.exercise)));

CREATE TABLE training.program_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    week integer NOT NULL,
    day text NOT NULL,
    exercise text NOT NULL,
    sets integer,
    reps text,
    weight numeric,
    notes text,
    rest text,
    order_index integer DEFAULT 0,
    scheduled_date date,
    week_number integer,
    session_label text,
    session_key text,
    suggested_sets jsonb,
    coach_notes text,
    superset_group text,
    user_id text DEFAULT 'brian'::text NOT NULL
);

COMMENT ON COLUMN training.program_staging.weight IS 'For non-protocol exercises: working weight. For protocol exercises: activation weight (use top_weight for top set).';

CREATE VIEW training.program_staging_full WITH (security_invoker='true') AS
 SELECT p.id,
    p.created_at,
    p.week,
    p.week_number,
    p.day,
    p.session_label,
    p.scheduled_date,
    p.session_key,
    p.order_index,
    p.exercise,
    e.badge,
    e.unit,
    e.rep_type,
    e.description,
    p.sets,
    p.reps,
    p.rest,
    p.weight,
    p.suggested_sets,
    p.coach_notes,
    p.superset_group,
    p.user_id
   FROM (training.program_staging p
     LEFT JOIN training.exercises e ON ((e.name = p.exercise)));

CREATE TABLE training.sessions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    date text NOT NULL,
    day text NOT NULL,
    notes text,
    exercises jsonb NOT NULL,
    logged_at timestamp with time zone DEFAULT now(),
    program_session_key text,
    skipped boolean DEFAULT false,
    workout_time text,
    user_id text DEFAULT 'brian'::text NOT NULL
);

CREATE TABLE training.sessions_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    date text NOT NULL,
    day text NOT NULL,
    notes text,
    exercises jsonb NOT NULL,
    logged_at timestamp with time zone DEFAULT now(),
    program_session_key text,
    skipped boolean DEFAULT false,
    workout_time text,
    user_id text DEFAULT 'brian'::text NOT NULL
);

CREATE TABLE training.user_measurements (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    logged_at date DEFAULT CURRENT_DATE NOT NULL,
    weight_kg numeric,
    body_fat_pct numeric,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    user_id text DEFAULT 'brian'::text NOT NULL
);

CREATE TABLE training.user_measurements_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    logged_at date DEFAULT CURRENT_DATE NOT NULL,
    weight_kg numeric,
    body_fat_pct numeric,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    user_id text DEFAULT 'brian'::text NOT NULL
);

CREATE TABLE training.user_profile (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text,
    dob date,
    height_cm numeric,
    training_days_per_week integer,
    preferred_days text[],
    training_window_start time without time zone,
    training_window_end time without time zone,
    goals text[],
    injuries text,
    experience_level text,
    equipment text[],
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    nutrition_notes text,
    diet_type text,
    fasting_window text,
    gender text,
    nutrition_goal text,
    activity_level text,
    macro_targets jsonb,
    macro_targets_history jsonb DEFAULT '[]'::jsonb NOT NULL,
    user_id text DEFAULT 'brian'::text NOT NULL,
    carbohydrate_preference text,
    added_sugar_preference text,
    CONSTRAINT user_profile_added_sugar_preference_check CHECK ((added_sugar_preference = ANY (ARRAY['No preference'::text, 'No / low added sugar'::text]))),
    CONSTRAINT user_profile_carbohydrate_preference_check CHECK ((carbohydrate_preference = ANY (ARRAY['Balanced'::text, 'Lower carbohydrate'::text])))
);

CREATE TABLE training.user_profile_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text,
    dob date,
    height_cm numeric,
    training_days_per_week integer,
    preferred_days text[],
    training_window_start time without time zone,
    training_window_end time without time zone,
    goals text[],
    injuries text,
    experience_level text,
    equipment text[],
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    nutrition_notes text,
    diet_type text,
    fasting_window text,
    gender text,
    nutrition_goal text,
    activity_level text,
    macro_targets jsonb,
    macro_targets_history jsonb DEFAULT '[]'::jsonb NOT NULL,
    user_id text DEFAULT 'brian'::text NOT NULL,
    carbohydrate_preference text,
    added_sugar_preference text,
    CONSTRAINT user_profile_staging_added_sugar_preference_check CHECK ((added_sugar_preference = ANY (ARRAY['No preference'::text, 'No / low added sugar'::text]))),
    CONSTRAINT user_profile_staging_carbohydrate_preference_check CHECK ((carbohydrate_preference = ANY (ARRAY['Balanced'::text, 'Lower carbohydrate'::text])))
);

CREATE TABLE training.daily_logs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id text NOT NULL,
    log_date date DEFAULT CURRENT_DATE NOT NULL,
    sleep_score smallint,
    sleep_duration_minutes smallint,
    energy smallint,
    stress smallint,
    mood smallint,
    soreness smallint,
    work_hours numeric(4,1),
    stool_type smallint,
    no_bowel_movement boolean DEFAULT false NOT NULL,
    had_alcohol boolean DEFAULT false NOT NULL,
    had_caffeine boolean DEFAULT false NOT NULL,
    took_magnesium boolean DEFAULT false NOT NULL,
    traveled boolean DEFAULT false NOT NULL,
    illness boolean DEFAULT false NOT NULL,
    first_calories_at time without time zone,
    last_calories_at time without time zone,
    food_entries jsonb DEFAULT '[]'::jsonb NOT NULL,
    notes text,
    coach_analysis jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    took_electrolytes boolean,
    had_protein_powder boolean,
    CONSTRAINT daily_logs_coach_analysis_object_check CHECK ((jsonb_typeof(coach_analysis) = 'object'::text)),
    CONSTRAINT daily_logs_energy_check CHECK (((energy >= 1) AND (energy <= 5))),
    CONSTRAINT daily_logs_food_entries_array_check CHECK ((jsonb_typeof(food_entries) = 'array'::text)),
    CONSTRAINT daily_logs_mood_check CHECK (((mood >= 1) AND (mood <= 5))),
    CONSTRAINT daily_logs_sleep_duration_check CHECK (((sleep_duration_minutes >= 0) AND (sleep_duration_minutes <= 1440))),
    CONSTRAINT daily_logs_sleep_score_check CHECK (((sleep_score >= 0) AND (sleep_score <= 100))),
    CONSTRAINT daily_logs_soreness_check CHECK (((soreness >= 1) AND (soreness <= 5))),
    CONSTRAINT daily_logs_stool_choice_check CHECK ((NOT (no_bowel_movement AND (stool_type IS NOT NULL)))),
    CONSTRAINT daily_logs_stool_type_check CHECK (((stool_type >= 1) AND (stool_type <= 7))),
    CONSTRAINT daily_logs_stress_check CHECK (((stress >= 1) AND (stress <= 5))),
    CONSTRAINT daily_logs_work_hours_check CHECK (((work_hours >= (0)::numeric) AND (work_hours <= (24)::numeric)))
);

COMMENT ON TABLE training.daily_logs IS 'Production user-owned Daily Log records. One row per app user and local calendar date.';

COMMENT ON COLUMN training.daily_logs.food_entries IS 'User-entered JSON array of {id, time, description, photos[]}; photo objects contain private Storage metadata only.';

COMMENT ON COLUMN training.daily_logs.coach_analysis IS 'Coach-derived structured analysis kept separate from user-entered fields.';

COMMENT ON COLUMN training.daily_logs.took_electrolytes IS 'Whether electrolytes were intentionally consumed that day; null means not captured on the historical row.';

COMMENT ON COLUMN training.daily_logs.had_protein_powder IS 'Whether protein powder was consumed that day; null means not captured on the historical row.';

CREATE TABLE training.daily_logs_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id text NOT NULL,
    log_date date DEFAULT CURRENT_DATE NOT NULL,
    sleep_score smallint,
    sleep_duration_minutes smallint,
    energy smallint,
    stress smallint,
    mood smallint,
    soreness smallint,
    work_hours numeric(4,1),
    stool_type smallint,
    no_bowel_movement boolean DEFAULT false NOT NULL,
    had_alcohol boolean DEFAULT false NOT NULL,
    had_caffeine boolean DEFAULT false NOT NULL,
    took_magnesium boolean DEFAULT false NOT NULL,
    traveled boolean DEFAULT false NOT NULL,
    illness boolean DEFAULT false NOT NULL,
    first_calories_at time without time zone,
    last_calories_at time without time zone,
    food_entries jsonb DEFAULT '[]'::jsonb NOT NULL,
    notes text,
    coach_analysis jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    took_electrolytes boolean,
    had_protein_powder boolean,
    CONSTRAINT daily_logs_coach_analysis_object_check CHECK ((jsonb_typeof(coach_analysis) = 'object'::text)),
    CONSTRAINT daily_logs_energy_check CHECK (((energy >= 1) AND (energy <= 5))),
    CONSTRAINT daily_logs_food_entries_array_check CHECK ((jsonb_typeof(food_entries) = 'array'::text)),
    CONSTRAINT daily_logs_mood_check CHECK (((mood >= 1) AND (mood <= 5))),
    CONSTRAINT daily_logs_sleep_duration_check CHECK (((sleep_duration_minutes >= 0) AND (sleep_duration_minutes <= 1440))),
    CONSTRAINT daily_logs_sleep_score_check CHECK (((sleep_score >= 0) AND (sleep_score <= 100))),
    CONSTRAINT daily_logs_soreness_check CHECK (((soreness >= 1) AND (soreness <= 5))),
    CONSTRAINT daily_logs_stool_choice_check CHECK ((NOT (no_bowel_movement AND (stool_type IS NOT NULL)))),
    CONSTRAINT daily_logs_stool_type_check CHECK (((stool_type >= 1) AND (stool_type <= 7))),
    CONSTRAINT daily_logs_stress_check CHECK (((stress >= 1) AND (stress <= 5))),
    CONSTRAINT daily_logs_work_hours_check CHECK (((work_hours >= (0)::numeric) AND (work_hours <= (24)::numeric)))
);

COMMENT ON TABLE training.daily_logs_staging IS 'Staging-only user-owned Daily Log records. Rows are never promoted or copied to production.';

COMMENT ON COLUMN training.daily_logs_staging.food_entries IS 'User-entered JSON array of {id, time, description, photos[]}; photo objects contain private Storage metadata only.';

COMMENT ON COLUMN training.daily_logs_staging.took_electrolytes IS 'Staging equivalent of the production Daily Context electrolytes flag.';

COMMENT ON COLUMN training.daily_logs_staging.had_protein_powder IS 'Staging equivalent of the production Daily Context protein powder flag.';

CREATE TABLE training.invitation_requests (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    email text NOT NULL,
    source text DEFAULT 'marketing_home'::text NOT NULL,
    status text DEFAULT 'new'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    notified_at timestamp with time zone,
    CONSTRAINT invitation_requests_email_format CHECK ((email ~* '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'::text)),
    CONSTRAINT invitation_requests_email_length CHECK (((char_length(email) >= 3) AND (char_length(email) <= 320))),
    CONSTRAINT invitation_requests_name_length CHECK (((char_length(btrim(name)) >= 1) AND (char_length(btrim(name)) <= 120))),
    CONSTRAINT invitation_requests_source_check CHECK ((source = 'marketing_home'::text)),
    CONSTRAINT invitation_requests_status_check CHECK ((status = ANY (ARRAY['new'::text, 'invited'::text, 'declined'::text, 'spam'::text])))
);

COMMENT ON TABLE training.invitation_requests IS 'Public marketing-site invitation requests. No workout or profile data is stored here.';

COMMENT ON COLUMN training.invitation_requests.notified_at IS 'Time the event-driven invitation email was queued for asynchronous delivery.';

CREATE TABLE training.nutrition_ai_runs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id text NOT NULL,
    log_date date NOT NULL,
    purpose text DEFAULT 'food_estimation'::text NOT NULL,
    entry_ids text[] DEFAULT '{}'::text[] NOT NULL,
    provider text,
    model text,
    prompt_version text NOT NULL,
    status text NOT NULL,
    input_hash text,
    output_hash text,
    latency_ms integer,
    error_code text,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    prompt_tokens integer,
    completion_tokens integer,
    total_tokens integer,
    cost_usd numeric(12,8),
    image_count integer DEFAULT 0 NOT NULL,
    generation_id text,
    CONSTRAINT nutrition_ai_runs_completion_tokens_check CHECK (((completion_tokens IS NULL) OR (completion_tokens >= 0))),
    CONSTRAINT nutrition_ai_runs_cost_usd_check CHECK (((cost_usd IS NULL) OR (cost_usd >= (0)::numeric))),
    CONSTRAINT nutrition_ai_runs_image_count_check CHECK ((image_count >= 0)),
    CONSTRAINT nutrition_ai_runs_latency_ms_check CHECK (((latency_ms IS NULL) OR (latency_ms >= 0))),
    CONSTRAINT nutrition_ai_runs_prompt_tokens_check CHECK (((prompt_tokens IS NULL) OR (prompt_tokens >= 0))),
    CONSTRAINT nutrition_ai_runs_status_check CHECK ((status = ANY (ARRAY['succeeded'::text, 'failed'::text]))),
    CONSTRAINT nutrition_ai_runs_total_tokens_check CHECK (((total_tokens IS NULL) OR (total_tokens >= 0)))
);

COMMENT ON TABLE training.nutrition_ai_runs IS 'Production metadata-only audit log for nutrition model calls; raw prompts and responses are not stored.';

COMMENT ON COLUMN training.nutrition_ai_runs.cost_usd IS 'Provider-reported inference cost for this model call, excluding credit-purchase fees.';

CREATE TABLE training.nutrition_ai_runs_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id text NOT NULL,
    log_date date NOT NULL,
    purpose text DEFAULT 'food_estimation'::text NOT NULL,
    entry_ids text[] DEFAULT '{}'::text[] NOT NULL,
    provider text,
    model text,
    prompt_version text NOT NULL,
    status text NOT NULL,
    input_hash text,
    output_hash text,
    latency_ms integer,
    error_code text,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    prompt_tokens integer,
    completion_tokens integer,
    total_tokens integer,
    cost_usd numeric(12,8),
    image_count integer DEFAULT 0 NOT NULL,
    generation_id text,
    CONSTRAINT nutrition_ai_runs_latency_ms_check CHECK (((latency_ms IS NULL) OR (latency_ms >= 0))),
    CONSTRAINT nutrition_ai_runs_staging_completion_tokens_check CHECK (((completion_tokens IS NULL) OR (completion_tokens >= 0))),
    CONSTRAINT nutrition_ai_runs_staging_cost_usd_check CHECK (((cost_usd IS NULL) OR (cost_usd >= (0)::numeric))),
    CONSTRAINT nutrition_ai_runs_staging_image_count_check CHECK ((image_count >= 0)),
    CONSTRAINT nutrition_ai_runs_staging_prompt_tokens_check CHECK (((prompt_tokens IS NULL) OR (prompt_tokens >= 0))),
    CONSTRAINT nutrition_ai_runs_staging_total_tokens_check CHECK (((total_tokens IS NULL) OR (total_tokens >= 0))),
    CONSTRAINT nutrition_ai_runs_status_check CHECK ((status = ANY (ARRAY['succeeded'::text, 'failed'::text])))
);

COMMENT ON TABLE training.nutrition_ai_runs_staging IS 'Staging-only metadata audit log for nutrition model calls; raw prompts and responses are not stored.';

COMMENT ON COLUMN training.nutrition_ai_runs_staging.cost_usd IS 'Provider-reported inference cost for this staging model call, excluding credit-purchase fees.';

CREATE TABLE training.nutrition_day_targets (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id text NOT NULL,
    target_date date NOT NULL,
    day_type text NOT NULL,
    status text DEFAULT 'provisional'::text NOT NULL,
    engine_version text NOT NULL,
    input_hash text NOT NULL,
    input_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    reason_codes text[] DEFAULT '{}'::text[] NOT NULL,
    energy_kcal integer NOT NULL,
    protein_g numeric(6,1) NOT NULL,
    carbs_g numeric(6,1) NOT NULL,
    fat_g numeric(6,1) NOT NULL,
    fiber_g numeric(6,1),
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    CONSTRAINT nutrition_day_targets_carbs_g_check CHECK (((carbs_g >= (0)::numeric) AND (carbs_g <= (1000)::numeric))),
    CONSTRAINT nutrition_day_targets_day_type_check CHECK ((day_type = ANY (ARRAY['training'::text, 'rest'::text]))),
    CONSTRAINT nutrition_day_targets_energy_kcal_check CHECK (((energy_kcal >= 800) AND (energy_kcal <= 6000))),
    CONSTRAINT nutrition_day_targets_energy_reconciles CHECK ((abs(((energy_kcal)::numeric - (((protein_g * (4)::numeric) + (carbs_g * (4)::numeric)) + (fat_g * (9)::numeric)))) <= (25)::numeric)),
    CONSTRAINT nutrition_day_targets_fat_g_check CHECK (((fat_g >= (0)::numeric) AND (fat_g <= (500)::numeric))),
    CONSTRAINT nutrition_day_targets_fiber_g_check CHECK (((fiber_g >= (0)::numeric) AND (fiber_g <= (150)::numeric))),
    CONSTRAINT nutrition_day_targets_input_snapshot_check CHECK ((jsonb_typeof(input_snapshot) = 'object'::text)),
    CONSTRAINT nutrition_day_targets_protein_g_check CHECK (((protein_g >= (0)::numeric) AND (protein_g <= (500)::numeric))),
    CONSTRAINT nutrition_day_targets_status_check CHECK ((status = ANY (ARRAY['provisional'::text, 'calibrated'::text, 'manual'::text])))
);

COMMENT ON TABLE training.nutrition_day_targets IS 'Production versioned daily calorie and macro target snapshots.';

CREATE TABLE training.nutrition_day_targets_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id text NOT NULL,
    target_date date NOT NULL,
    day_type text NOT NULL,
    status text DEFAULT 'provisional'::text NOT NULL,
    engine_version text NOT NULL,
    input_hash text NOT NULL,
    input_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    reason_codes text[] DEFAULT '{}'::text[] NOT NULL,
    energy_kcal integer NOT NULL,
    protein_g numeric(6,1) NOT NULL,
    carbs_g numeric(6,1) NOT NULL,
    fat_g numeric(6,1) NOT NULL,
    fiber_g numeric(6,1),
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    CONSTRAINT nutrition_day_targets_carbs_g_check CHECK (((carbs_g >= (0)::numeric) AND (carbs_g <= (1000)::numeric))),
    CONSTRAINT nutrition_day_targets_day_type_check CHECK ((day_type = ANY (ARRAY['training'::text, 'rest'::text]))),
    CONSTRAINT nutrition_day_targets_energy_kcal_check CHECK (((energy_kcal >= 800) AND (energy_kcal <= 6000))),
    CONSTRAINT nutrition_day_targets_energy_reconciles CHECK ((abs(((energy_kcal)::numeric - (((protein_g * (4)::numeric) + (carbs_g * (4)::numeric)) + (fat_g * (9)::numeric)))) <= (25)::numeric)),
    CONSTRAINT nutrition_day_targets_fat_g_check CHECK (((fat_g >= (0)::numeric) AND (fat_g <= (500)::numeric))),
    CONSTRAINT nutrition_day_targets_fiber_g_check CHECK (((fiber_g >= (0)::numeric) AND (fiber_g <= (150)::numeric))),
    CONSTRAINT nutrition_day_targets_input_snapshot_check CHECK ((jsonb_typeof(input_snapshot) = 'object'::text)),
    CONSTRAINT nutrition_day_targets_protein_g_check CHECK (((protein_g >= (0)::numeric) AND (protein_g <= (500)::numeric))),
    CONSTRAINT nutrition_day_targets_status_check CHECK ((status = ANY (ARRAY['provisional'::text, 'calibrated'::text, 'manual'::text])))
);

COMMENT ON TABLE training.nutrition_day_targets_staging IS 'Staging-only versioned daily calorie and macro target snapshots.';

CREATE TABLE training.nutrition_food_memory (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id text NOT NULL,
    canonical_key text NOT NULL,
    canonical_name text NOT NULL,
    aliases text[] DEFAULT '{}'::text[] NOT NULL,
    serving_description text,
    latest_raw_description text,
    energy_kcal numeric(8,1) NOT NULL,
    protein_g numeric(7,1) NOT NULL,
    carbs_g numeric(7,1) NOT NULL,
    fat_g numeric(7,1) NOT NULL,
    fiber_g numeric(7,1),
    assumptions jsonb DEFAULT '[]'::jsonb NOT NULL,
    confidence numeric(4,3) DEFAULT 0.5 NOT NULL,
    source text DEFAULT 'ai_estimate'::text NOT NULL,
    provider text,
    model text,
    prompt_version text,
    times_used integer DEFAULT 1 NOT NULL,
    user_confirmed boolean DEFAULT false NOT NULL,
    last_used_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    description_patterns text[] DEFAULT '{}'::text[] NOT NULL,
    portion_notes jsonb DEFAULT '{}'::jsonb NOT NULL,
    correction_count integer DEFAULT 0 NOT NULL,
    display_name text,
    needs_reestimate boolean DEFAULT false NOT NULL,
    CONSTRAINT nutrition_food_memory_assumptions_check CHECK ((jsonb_typeof(assumptions) = 'array'::text)),
    CONSTRAINT nutrition_food_memory_carbs_g_check CHECK (((carbs_g >= (0)::numeric) AND (carbs_g <= (2000)::numeric))),
    CONSTRAINT nutrition_food_memory_confidence_check CHECK (((confidence >= (0)::numeric) AND (confidence <= (1)::numeric))),
    CONSTRAINT nutrition_food_memory_correction_count_check CHECK ((correction_count >= 0)),
    CONSTRAINT nutrition_food_memory_display_name_check CHECK (((display_name IS NULL) OR ((char_length(display_name) >= 1) AND (char_length(display_name) <= 60)))),
    CONSTRAINT nutrition_food_memory_energy_kcal_check CHECK (((energy_kcal >= (0)::numeric) AND (energy_kcal <= (10000)::numeric))),
    CONSTRAINT nutrition_food_memory_fat_g_check CHECK (((fat_g >= (0)::numeric) AND (fat_g <= (1000)::numeric))),
    CONSTRAINT nutrition_food_memory_fiber_g_check CHECK (((fiber_g >= (0)::numeric) AND (fiber_g <= (500)::numeric))),
    CONSTRAINT nutrition_food_memory_portion_notes_check CHECK ((jsonb_typeof(portion_notes) = 'object'::text)),
    CONSTRAINT nutrition_food_memory_protein_g_check CHECK (((protein_g >= (0)::numeric) AND (protein_g <= (1000)::numeric))),
    CONSTRAINT nutrition_food_memory_source_check CHECK ((source = ANY (ARRAY['ai_estimate'::text, 'user_corrected'::text, 'product_label'::text, 'database_match'::text]))),
    CONSTRAINT nutrition_food_memory_times_used_check CHECK ((times_used > 0))
);

COMMENT ON TABLE training.nutrition_food_memory IS 'Production user-owned recurring foods and meals with reusable nutrient estimates.';

COMMENT ON COLUMN training.nutrition_food_memory.portion_notes IS 'Structured serving and visual portion cues reused in later food estimates.';

COMMENT ON COLUMN training.nutrition_food_memory.display_name IS 'Optional user-chosen short label shown in reusable-food controls.';

COMMENT ON COLUMN training.nutrition_food_memory.needs_reestimate IS 'True when the saved recipe changed and nutrient values must be refreshed on next use.';

CREATE TABLE training.nutrition_food_memory_staging (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id text NOT NULL,
    canonical_key text NOT NULL,
    canonical_name text NOT NULL,
    aliases text[] DEFAULT '{}'::text[] NOT NULL,
    serving_description text,
    latest_raw_description text,
    energy_kcal numeric(8,1) NOT NULL,
    protein_g numeric(7,1) NOT NULL,
    carbs_g numeric(7,1) NOT NULL,
    fat_g numeric(7,1) NOT NULL,
    fiber_g numeric(7,1),
    assumptions jsonb DEFAULT '[]'::jsonb NOT NULL,
    confidence numeric(4,3) DEFAULT 0.5 NOT NULL,
    source text DEFAULT 'ai_estimate'::text NOT NULL,
    provider text,
    model text,
    prompt_version text,
    times_used integer DEFAULT 1 NOT NULL,
    user_confirmed boolean DEFAULT false NOT NULL,
    last_used_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    created_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()) NOT NULL,
    description_patterns text[] DEFAULT '{}'::text[] NOT NULL,
    portion_notes jsonb DEFAULT '{}'::jsonb NOT NULL,
    correction_count integer DEFAULT 0 NOT NULL,
    display_name text,
    needs_reestimate boolean DEFAULT false NOT NULL,
    CONSTRAINT nutrition_food_memory_assumptions_check CHECK ((jsonb_typeof(assumptions) = 'array'::text)),
    CONSTRAINT nutrition_food_memory_carbs_g_check CHECK (((carbs_g >= (0)::numeric) AND (carbs_g <= (2000)::numeric))),
    CONSTRAINT nutrition_food_memory_confidence_check CHECK (((confidence >= (0)::numeric) AND (confidence <= (1)::numeric))),
    CONSTRAINT nutrition_food_memory_energy_kcal_check CHECK (((energy_kcal >= (0)::numeric) AND (energy_kcal <= (10000)::numeric))),
    CONSTRAINT nutrition_food_memory_fat_g_check CHECK (((fat_g >= (0)::numeric) AND (fat_g <= (1000)::numeric))),
    CONSTRAINT nutrition_food_memory_fiber_g_check CHECK (((fiber_g >= (0)::numeric) AND (fiber_g <= (500)::numeric))),
    CONSTRAINT nutrition_food_memory_protein_g_check CHECK (((protein_g >= (0)::numeric) AND (protein_g <= (1000)::numeric))),
    CONSTRAINT nutrition_food_memory_source_check CHECK ((source = ANY (ARRAY['ai_estimate'::text, 'user_corrected'::text, 'product_label'::text, 'database_match'::text]))),
    CONSTRAINT nutrition_food_memory_staging_correction_count_check CHECK ((correction_count >= 0)),
    CONSTRAINT nutrition_food_memory_staging_display_name_check CHECK (((display_name IS NULL) OR ((char_length(display_name) >= 1) AND (char_length(display_name) <= 60)))),
    CONSTRAINT nutrition_food_memory_staging_portion_notes_check CHECK ((jsonb_typeof(portion_notes) = 'object'::text)),
    CONSTRAINT nutrition_food_memory_times_used_check CHECK ((times_used > 0))
);

COMMENT ON TABLE training.nutrition_food_memory_staging IS 'Staging-only user-owned recurring foods and meals with reusable nutrient estimates.';

COMMENT ON COLUMN training.nutrition_food_memory_staging.portion_notes IS 'Structured serving and visual portion cues reused in later staging food estimates.';

COMMENT ON COLUMN training.nutrition_food_memory_staging.display_name IS 'Optional user-chosen short label shown in staging reusable-food controls.';

COMMENT ON COLUMN training.nutrition_food_memory_staging.needs_reestimate IS 'True when the staging saved recipe changed and nutrient values must be refreshed on next use.';

ALTER TABLE ONLY training.app_users
    ADD CONSTRAINT app_users_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.app_users_staging
    ADD CONSTRAINT app_users_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.daily_logs
    ADD CONSTRAINT daily_logs_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.daily_logs_staging
    ADD CONSTRAINT daily_logs_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.daily_logs_staging
    ADD CONSTRAINT daily_logs_staging_user_id_log_date_key UNIQUE (user_id, log_date);

ALTER TABLE ONLY training.daily_logs
    ADD CONSTRAINT daily_logs_user_date_key UNIQUE (user_id, log_date);

ALTER TABLE ONLY training.exercises
    ADD CONSTRAINT exercises_pkey PRIMARY KEY (name);

ALTER TABLE ONLY training.invitation_requests
    ADD CONSTRAINT invitation_requests_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.monthly_program
    ADD CONSTRAINT monthly_program_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.monthly_program_staging
    ADD CONSTRAINT monthly_program_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.nutrition_ai_runs
    ADD CONSTRAINT nutrition_ai_runs_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.nutrition_ai_runs_staging
    ADD CONSTRAINT nutrition_ai_runs_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.nutrition_day_targets
    ADD CONSTRAINT nutrition_day_targets_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.nutrition_day_targets_staging
    ADD CONSTRAINT nutrition_day_targets_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.nutrition_day_targets_staging
    ADD CONSTRAINT nutrition_day_targets_staging_user_id_target_date_key UNIQUE (user_id, target_date);

ALTER TABLE ONLY training.nutrition_day_targets
    ADD CONSTRAINT nutrition_day_targets_user_date_key UNIQUE (user_id, target_date);

ALTER TABLE ONLY training.nutrition_food_memory
    ADD CONSTRAINT nutrition_food_memory_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.nutrition_food_memory_staging
    ADD CONSTRAINT nutrition_food_memory_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.nutrition_food_memory_staging
    ADD CONSTRAINT nutrition_food_memory_staging_user_id_canonical_key_key UNIQUE (user_id, canonical_key);

ALTER TABLE ONLY training.nutrition_food_memory
    ADD CONSTRAINT nutrition_food_memory_user_key UNIQUE (user_id, canonical_key);

ALTER TABLE ONLY training.program
    ADD CONSTRAINT program_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.program_staging
    ADD CONSTRAINT program_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.sessions
    ADD CONSTRAINT sessions_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.sessions_staging
    ADD CONSTRAINT sessions_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.user_measurements
    ADD CONSTRAINT user_measurements_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.user_measurements_staging
    ADD CONSTRAINT user_measurements_staging_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.user_profile
    ADD CONSTRAINT user_profile_pkey PRIMARY KEY (id);

ALTER TABLE ONLY training.user_profile_staging
    ADD CONSTRAINT user_profile_staging_pkey PRIMARY KEY (id);

CREATE UNIQUE INDEX app_users_auth_user_id_uidx ON training.app_users USING btree (auth_user_id) WHERE (auth_user_id IS NOT NULL);

CREATE UNIQUE INDEX app_users_email_uidx ON training.app_users USING btree (lower(email)) WHERE (email IS NOT NULL);

CREATE UNIQUE INDEX app_users_staging_auth_user_id_uidx ON training.app_users_staging USING btree (auth_user_id) WHERE (auth_user_id IS NOT NULL);

CREATE UNIQUE INDEX app_users_staging_email_uidx ON training.app_users_staging USING btree (lower(email)) WHERE (email IS NOT NULL);

CREATE UNIQUE INDEX app_users_staging_user_id_uidx ON training.app_users_staging USING btree (user_id);

CREATE UNIQUE INDEX app_users_user_id_uidx ON training.app_users USING btree (user_id);

CREATE INDEX invitation_requests_created_at_idx ON training.invitation_requests USING btree (created_at DESC);

CREATE UNIQUE INDEX invitation_requests_email_unique ON training.invitation_requests USING btree (lower(email));

CREATE UNIQUE INDEX user_profile_staging_user_id_uidx ON training.user_profile_staging USING btree (user_id);

CREATE UNIQUE INDEX user_profile_user_id_uidx ON training.user_profile USING btree (user_id);

CREATE TRIGGER invitation_request_email_webhook AFTER INSERT ON training.invitation_requests FOR EACH ROW EXECUTE FUNCTION training_private.enqueue_invitation_notification();

CREATE TRIGGER phase3_touch_updated_at_app_users BEFORE UPDATE ON training.app_users FOR EACH ROW EXECUTE FUNCTION training_private.phase3_touch_updated_at();

CREATE TRIGGER phase3_touch_updated_at_app_users_staging BEFORE UPDATE ON training.app_users_staging FOR EACH ROW EXECUTE FUNCTION training_private.phase3_touch_updated_at();

CREATE TRIGGER touch_updated_at_daily_logs BEFORE UPDATE ON training.daily_logs FOR EACH ROW EXECUTE FUNCTION training_private.phase3_touch_updated_at();

CREATE TRIGGER touch_updated_at_daily_logs_staging BEFORE UPDATE ON training.daily_logs_staging FOR EACH ROW EXECUTE FUNCTION training_private.phase3_touch_updated_at();

CREATE TRIGGER touch_updated_at_nutrition_day_targets BEFORE UPDATE ON training.nutrition_day_targets FOR EACH ROW EXECUTE FUNCTION training_private.phase3_touch_updated_at();

CREATE TRIGGER touch_updated_at_nutrition_day_targets_staging BEFORE UPDATE ON training.nutrition_day_targets_staging FOR EACH ROW EXECUTE FUNCTION training_private.phase3_touch_updated_at();

CREATE TRIGGER touch_updated_at_nutrition_food_memory BEFORE UPDATE ON training.nutrition_food_memory FOR EACH ROW EXECUTE FUNCTION training_private.phase3_touch_updated_at();

CREATE TRIGGER touch_updated_at_nutrition_food_memory_staging BEFORE UPDATE ON training.nutrition_food_memory_staging FOR EACH ROW EXECUTE FUNCTION training_private.phase3_touch_updated_at();

CREATE TRIGGER trg_exercise_months_used AFTER INSERT OR DELETE ON training.monthly_program FOR EACH ROW EXECUTE FUNCTION training_private.update_exercise_months_used();

CREATE TRIGGER trg_set_session_key BEFORE INSERT OR UPDATE ON training.program FOR EACH ROW EXECUTE FUNCTION training_private.set_program_session_key();

CREATE TRIGGER trg_set_session_key_staging BEFORE INSERT OR UPDATE ON training.program_staging FOR EACH ROW EXECUTE FUNCTION training_private.set_program_session_key();

CREATE TRIGGER zz_normalize_session_program_key_scope BEFORE INSERT OR UPDATE ON training.sessions FOR EACH ROW EXECUTE FUNCTION training_private.normalize_session_record_program_session_key();

CREATE TRIGGER zz_normalize_session_program_key_scope BEFORE INSERT OR UPDATE ON training.sessions_staging FOR EACH ROW EXECUTE FUNCTION training_private.normalize_session_record_program_session_key();

CREATE TRIGGER zz_set_program_session_key_scope BEFORE INSERT OR UPDATE ON training.program FOR EACH ROW EXECUTE FUNCTION training_private.set_program_session_key();

CREATE TRIGGER zz_set_program_session_key_scope BEFORE INSERT OR UPDATE ON training.program_staging FOR EACH ROW EXECUTE FUNCTION training_private.set_program_session_key();

CREATE POLICY anon_select_exercises ON training.exercises FOR SELECT TO anon USING (true);

ALTER TABLE training.app_users ENABLE ROW LEVEL SECURITY;

CREATE POLICY app_users_select_self ON training.app_users FOR SELECT TO authenticated USING (((auth.uid() = auth_user_id) AND (is_active = true)));

ALTER TABLE training.app_users_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY app_users_staging_select_self ON training.app_users_staging FOR SELECT TO authenticated USING (((auth.uid() = auth_user_id) AND (is_active = true)));

CREATE POLICY authenticated_select_exercises ON training.exercises FOR SELECT TO authenticated USING (true);

ALTER TABLE training.daily_logs ENABLE ROW LEVEL SECURITY;

CREATE POLICY daily_logs_delete_own ON training.daily_logs FOR DELETE TO authenticated USING ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id)));

CREATE POLICY daily_logs_insert_own ON training.daily_logs FOR INSERT TO authenticated WITH CHECK ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id)));

CREATE POLICY daily_logs_select_own ON training.daily_logs FOR SELECT TO authenticated USING ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id)));

ALTER TABLE training.daily_logs_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY daily_logs_staging_delete_own ON training.daily_logs_staging FOR DELETE TO authenticated USING ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id)));

CREATE POLICY daily_logs_staging_insert_own ON training.daily_logs_staging FOR INSERT TO authenticated WITH CHECK ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id)));

CREATE POLICY daily_logs_staging_select_own ON training.daily_logs_staging FOR SELECT TO authenticated USING ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id)));

CREATE POLICY daily_logs_staging_update_own ON training.daily_logs_staging FOR UPDATE TO authenticated USING ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id))) WITH CHECK ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id)));

CREATE POLICY daily_logs_update_own ON training.daily_logs FOR UPDATE TO authenticated USING ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id))) WITH CHECK ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id)));

ALTER TABLE training.exercises ENABLE ROW LEVEL SECURITY;

ALTER TABLE training.invitation_requests ENABLE ROW LEVEL SECURITY;

ALTER TABLE training.monthly_program ENABLE ROW LEVEL SECURITY;

CREATE POLICY monthly_program_delete_own ON training.monthly_program FOR DELETE TO authenticated USING ((user_id = training_private.current_app_user_id()));

CREATE POLICY monthly_program_insert_own ON training.monthly_program FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_app_user_id()));

CREATE POLICY monthly_program_select_own ON training.monthly_program FOR SELECT TO authenticated USING ((user_id = training_private.current_app_user_id()));

ALTER TABLE training.monthly_program_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY monthly_program_staging_delete_own ON training.monthly_program_staging FOR DELETE TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY monthly_program_staging_insert_own ON training.monthly_program_staging FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY monthly_program_staging_select_own ON training.monthly_program_staging FOR SELECT TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY monthly_program_staging_update_own ON training.monthly_program_staging FOR UPDATE TO authenticated USING ((user_id = training_private.current_staging_app_user_id())) WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY monthly_program_update_own ON training.monthly_program FOR UPDATE TO authenticated USING ((user_id = training_private.current_app_user_id())) WITH CHECK ((user_id = training_private.current_app_user_id()));

ALTER TABLE training.nutrition_ai_runs ENABLE ROW LEVEL SECURITY;

CREATE POLICY nutrition_ai_runs_select_own ON training.nutrition_ai_runs FOR SELECT TO authenticated USING ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id)));

ALTER TABLE training.nutrition_ai_runs_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY nutrition_ai_runs_staging_select_own ON training.nutrition_ai_runs_staging FOR SELECT TO authenticated USING ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id)));

ALTER TABLE training.nutrition_day_targets ENABLE ROW LEVEL SECURITY;

CREATE POLICY nutrition_day_targets_own ON training.nutrition_day_targets TO authenticated USING ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id))) WITH CHECK ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id)));

ALTER TABLE training.nutrition_day_targets_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY nutrition_day_targets_staging_own ON training.nutrition_day_targets_staging TO authenticated USING ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id))) WITH CHECK ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id)));

ALTER TABLE training.nutrition_food_memory ENABLE ROW LEVEL SECURITY;

CREATE POLICY nutrition_food_memory_own ON training.nutrition_food_memory TO authenticated USING ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id))) WITH CHECK ((user_id = ( SELECT training_private.current_app_user_id() AS current_app_user_id)));

ALTER TABLE training.nutrition_food_memory_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY nutrition_food_memory_staging_own ON training.nutrition_food_memory_staging TO authenticated USING ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id))) WITH CHECK ((user_id = ( SELECT training_private.current_staging_app_user_id() AS current_staging_app_user_id)));

ALTER TABLE training.program ENABLE ROW LEVEL SECURITY;

CREATE POLICY program_delete_own ON training.program FOR DELETE TO authenticated USING ((user_id = training_private.current_app_user_id()));

CREATE POLICY program_insert_own ON training.program FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_app_user_id()));

CREATE POLICY program_select_own ON training.program FOR SELECT TO authenticated USING ((user_id = training_private.current_app_user_id()));

ALTER TABLE training.program_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY program_staging_delete_own ON training.program_staging FOR DELETE TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY program_staging_insert_own ON training.program_staging FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY program_staging_select_own ON training.program_staging FOR SELECT TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY program_staging_update_own ON training.program_staging FOR UPDATE TO authenticated USING ((user_id = training_private.current_staging_app_user_id())) WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY program_update_own ON training.program FOR UPDATE TO authenticated USING ((user_id = training_private.current_app_user_id())) WITH CHECK ((user_id = training_private.current_app_user_id()));

CREATE POLICY "public can request an invitation" ON training.invitation_requests FOR INSERT TO authenticated, anon WITH CHECK (((status = 'new'::text) AND (source = 'marketing_home'::text) AND (notified_at IS NULL) AND ((created_at >= (now() - '00:05:00'::interval)) AND (created_at <= (now() + '00:05:00'::interval)))));

ALTER TABLE training.sessions ENABLE ROW LEVEL SECURITY;

CREATE POLICY sessions_delete_own ON training.sessions FOR DELETE TO authenticated USING ((user_id = training_private.current_app_user_id()));

CREATE POLICY sessions_insert_own ON training.sessions FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_app_user_id()));

CREATE POLICY sessions_select_own ON training.sessions FOR SELECT TO authenticated USING ((user_id = training_private.current_app_user_id()));

ALTER TABLE training.sessions_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY sessions_staging_delete_own ON training.sessions_staging FOR DELETE TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY sessions_staging_insert_own ON training.sessions_staging FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY sessions_staging_select_own ON training.sessions_staging FOR SELECT TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY sessions_staging_update_own ON training.sessions_staging FOR UPDATE TO authenticated USING ((user_id = training_private.current_staging_app_user_id())) WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY sessions_update_own ON training.sessions FOR UPDATE TO authenticated USING ((user_id = training_private.current_app_user_id())) WITH CHECK ((user_id = training_private.current_app_user_id()));

ALTER TABLE training.user_measurements ENABLE ROW LEVEL SECURITY;

CREATE POLICY user_measurements_delete_own ON training.user_measurements FOR DELETE TO authenticated USING ((user_id = training_private.current_app_user_id()));

CREATE POLICY user_measurements_insert_own ON training.user_measurements FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_app_user_id()));

CREATE POLICY user_measurements_select_own ON training.user_measurements FOR SELECT TO authenticated USING ((user_id = training_private.current_app_user_id()));

ALTER TABLE training.user_measurements_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY user_measurements_staging_delete_own ON training.user_measurements_staging FOR DELETE TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY user_measurements_staging_insert_own ON training.user_measurements_staging FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY user_measurements_staging_select_own ON training.user_measurements_staging FOR SELECT TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY user_measurements_staging_update_own ON training.user_measurements_staging FOR UPDATE TO authenticated USING ((user_id = training_private.current_staging_app_user_id())) WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY user_measurements_update_own ON training.user_measurements FOR UPDATE TO authenticated USING ((user_id = training_private.current_app_user_id())) WITH CHECK ((user_id = training_private.current_app_user_id()));

ALTER TABLE training.user_profile ENABLE ROW LEVEL SECURITY;

CREATE POLICY user_profile_delete_own ON training.user_profile FOR DELETE TO authenticated USING ((user_id = training_private.current_app_user_id()));

CREATE POLICY user_profile_insert_own ON training.user_profile FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_app_user_id()));

CREATE POLICY user_profile_select_own ON training.user_profile FOR SELECT TO authenticated USING ((user_id = training_private.current_app_user_id()));

ALTER TABLE training.user_profile_staging ENABLE ROW LEVEL SECURITY;

CREATE POLICY user_profile_staging_delete_own ON training.user_profile_staging FOR DELETE TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY user_profile_staging_insert_own ON training.user_profile_staging FOR INSERT TO authenticated WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY user_profile_staging_select_own ON training.user_profile_staging FOR SELECT TO authenticated USING ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY user_profile_staging_update_own ON training.user_profile_staging FOR UPDATE TO authenticated USING ((user_id = training_private.current_staging_app_user_id())) WITH CHECK ((user_id = training_private.current_staging_app_user_id()));

CREATE POLICY user_profile_update_own ON training.user_profile FOR UPDATE TO authenticated USING ((user_id = training_private.current_app_user_id())) WITH CHECK ((user_id = training_private.current_app_user_id()));

GRANT USAGE ON SCHEMA training TO anon;
GRANT USAGE ON SCHEMA training TO authenticated;
GRANT USAGE ON SCHEMA training TO service_role;

REVOKE ALL ON FUNCTION training_private.enqueue_invitation_notification() FROM PUBLIC;

GRANT ALL ON TABLE training.app_users TO service_role;
GRANT SELECT ON TABLE training.app_users TO authenticated;

GRANT ALL ON TABLE training.app_users_staging TO service_role;
GRANT SELECT ON TABLE training.app_users_staging TO authenticated;

GRANT ALL ON TABLE training.exercises TO service_role;
GRANT SELECT ON TABLE training.exercises TO anon;
GRANT SELECT ON TABLE training.exercises TO authenticated;

GRANT ALL ON TABLE training.monthly_program TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.monthly_program TO authenticated;

GRANT SELECT ON TABLE training.monthly_program_full TO authenticated;

GRANT ALL ON TABLE training.monthly_program_staging TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.monthly_program_staging TO authenticated;

GRANT SELECT ON TABLE training.monthly_program_staging_full TO authenticated;

GRANT ALL ON TABLE training.program TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.program TO authenticated;

GRANT SELECT ON TABLE training.program_full TO authenticated;

GRANT ALL ON TABLE training.program_staging TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.program_staging TO authenticated;

GRANT SELECT ON TABLE training.program_staging_full TO authenticated;

GRANT ALL ON TABLE training.sessions TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.sessions TO authenticated;

GRANT ALL ON TABLE training.sessions_staging TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.sessions_staging TO authenticated;

GRANT ALL ON TABLE training.user_measurements TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.user_measurements TO authenticated;

GRANT ALL ON TABLE training.user_measurements_staging TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.user_measurements_staging TO authenticated;

GRANT ALL ON TABLE training.user_profile TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.user_profile TO authenticated;

GRANT ALL ON TABLE training.user_profile_staging TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.user_profile_staging TO authenticated;

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.daily_logs TO authenticated;
GRANT ALL ON TABLE training.daily_logs TO service_role;

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.daily_logs_staging TO authenticated;
GRANT ALL ON TABLE training.daily_logs_staging TO service_role;

GRANT INSERT(name) ON TABLE training.invitation_requests TO anon;
GRANT INSERT(name) ON TABLE training.invitation_requests TO authenticated;

GRANT INSERT(email) ON TABLE training.invitation_requests TO anon;
GRANT INSERT(email) ON TABLE training.invitation_requests TO authenticated;

GRANT INSERT(source) ON TABLE training.invitation_requests TO anon;
GRANT INSERT(source) ON TABLE training.invitation_requests TO authenticated;

GRANT SELECT ON TABLE training.nutrition_ai_runs TO authenticated;
GRANT ALL ON TABLE training.nutrition_ai_runs TO service_role;

GRANT SELECT ON TABLE training.nutrition_ai_runs_staging TO authenticated;
GRANT ALL ON TABLE training.nutrition_ai_runs_staging TO service_role;

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.nutrition_day_targets TO authenticated;
GRANT ALL ON TABLE training.nutrition_day_targets TO service_role;

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.nutrition_day_targets_staging TO authenticated;
GRANT ALL ON TABLE training.nutrition_day_targets_staging TO service_role;

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.nutrition_food_memory TO authenticated;
GRANT ALL ON TABLE training.nutrition_food_memory TO service_role;

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE training.nutrition_food_memory_staging TO authenticated;
GRANT ALL ON TABLE training.nutrition_food_memory_staging TO service_role;

revoke all on all functions in schema training_private from public;
grant usage on schema training_private to authenticated, service_role;
grant execute on function training_private.current_app_user_id(), training_private.current_staging_app_user_id(),
  training_private.normalize_scoped_session_key(text, text) to authenticated, service_role;
alter table training.invitation_requests disable trigger invitation_request_email_webhook;

-- Only mapped training members may use their own folder in this dedicated bucket.
create policy training_food_photos_staging_select on storage.objects
for select to authenticated using (bucket_id = 'daily-log-food-photos' and (storage.foldername(name))[1] = 'staging' and (storage.foldername(name))[2] = (select auth.uid())::text and (select training_private.current_staging_app_user_id()) is not null);
create policy training_food_photos_staging_insert on storage.objects
for insert to authenticated with check (bucket_id = 'daily-log-food-photos' and (storage.foldername(name))[1] = 'staging' and (storage.foldername(name))[2] = (select auth.uid())::text and (select training_private.current_staging_app_user_id()) is not null);
create policy training_food_photos_staging_delete on storage.objects
for delete to authenticated using (bucket_id = 'daily-log-food-photos' and (storage.foldername(name))[1] = 'staging' and (storage.foldername(name))[2] = (select auth.uid())::text and (select training_private.current_staging_app_user_id()) is not null);
create policy training_food_photos_production_select on storage.objects
for select to authenticated using (bucket_id = 'daily-log-food-photos' and (storage.foldername(name))[1] = 'production' and (storage.foldername(name))[2] = (select auth.uid())::text and (select training_private.current_app_user_id()) is not null);
create policy training_food_photos_production_insert on storage.objects
for insert to authenticated with check (bucket_id = 'daily-log-food-photos' and (storage.foldername(name))[1] = 'production' and (storage.foldername(name))[2] = (select auth.uid())::text and (select training_private.current_app_user_id()) is not null);
create policy training_food_photos_production_delete on storage.objects
for delete to authenticated using (bucket_id = 'daily-log-food-photos' and (storage.foldername(name))[1] = 'production' and (storage.foldername(name))[2] = (select auth.uid())::text and (select training_private.current_app_user_id()) is not null);
