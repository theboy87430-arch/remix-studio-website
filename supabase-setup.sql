-- Higgsfield-style AI Remix Platform — Phase 2 database setup
-- Run ONLY in the NEW Supabase project for this platform.
-- Never run this in the yt Studio or Luma Studio project.
create extension if not exists pgcrypto;

-- ---------- Settings (admin pricing) ----------
create table if not exists public.platform_settings (
  id integer primary key default 1 check (id = 1),
  image_remix_cost integer not null default 10 check (image_remix_cost >= 0),
  video_5s_cost integer not null default 30 check (video_5s_cost >= 0),
  video_10s_cost integer not null default 50 check (video_10s_cost >= 0),
  signup_bonus integer not null default 20 check (signup_bonus >= 0),
  moderation_enabled boolean not null default false,
  updated_at timestamptz not null default now()
);
insert into public.platform_settings (id) values (1) on conflict (id) do nothing;

-- ---------- Profiles & credit wallet ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text unique not null,
  email text,
  avatar_url text,
  bio text,
  role text not null default 'user' check (role in ('user','admin')),
  credits_balance integer not null default 0 check (credits_balance >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ---------- Templates ----------
create table if not exists public.media_items (
  id uuid primary key default gen_random_uuid(),
  creator_id uuid not null references public.profiles(id) on delete cascade,
  media_type text not null check (media_type in ('image','video')),
  title text not null,
  categories text[] not null default array['Trending']
    check (cardinality(categories) between 1 and 3),
  storage_path text not null,
  thumbnail_path text,
  duration_seconds integer check (duration_seconds is null or duration_seconds > 0),
  default_prompt text not null,
  visibility text not null default 'public' check (visibility in ('public','private')),
  is_featured boolean not null default false,
  status text not null default 'published' check (status in ('pending','published','rejected')),
  views_count bigint not null default 0,
  likes_count bigint not null default 0,
  remix_count bigint not null default 0,
  last_rewarded_views bigint not null default 0,
  last_rewarded_likes bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists media_items_feed_idx
  on public.media_items (status, visibility, media_type, created_at desc);
create index if not exists media_items_creator_idx on public.media_items (creator_id);

create table if not exists public.media_likes (
  media_id uuid not null references public.media_items(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (media_id, user_id)
);

create table if not exists public.media_views (
  media_id uuid not null references public.media_items(id) on delete cascade,
  viewer_key text not null,
  created_at timestamptz not null default now(),
  primary key (media_id, viewer_key)
);

-- ---------- Remix jobs ----------
create table if not exists public.remix_jobs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  template_id uuid not null references public.media_items(id) on delete restrict,
  media_type text not null check (media_type in ('image','video')),
  subject_path text,
  background_path text,
  style_path text,
  user_prompt text,
  aspect_ratio text check (aspect_ratio is null or aspect_ratio in ('9:16','16:9','1:1')),
  duration_seconds integer check (duration_seconds is null or duration_seconds in (5,10)),
  resolved_payload jsonb not null,
  credits_cost integer not null check (credits_cost >= 0),
  status text not null default 'queued'
    check (status in ('queued','processing','completed','failed')),
  output_path text,
  error_message text,
  created_at timestamptz not null default now(),
  completed_at timestamptz
);
create index if not exists remix_jobs_user_idx on public.remix_jobs (user_id, created_at desc);
create index if not exists remix_jobs_status_idx on public.remix_jobs (status, created_at);

-- ---------- Immutable credit ledger ----------
create table if not exists public.credit_ledger (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  amount integer not null,
  reason text not null check (reason in
    ('signup_bonus','remix_spend','remix_refund','admin_reward','admin_adjustment')),
  reference_id uuid,
  admin_note text,
  granted_by uuid references public.profiles(id),
  created_at timestamptz not null default now()
);
create index if not exists credit_ledger_user_idx on public.credit_ledger (user_id, created_at desc);

-- ---------- Helpers ----------
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end $$;

drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch before update on public.profiles
  for each row execute function public.touch_updated_at();
drop trigger if exists media_touch on public.media_items;
create trigger media_touch before update on public.media_items
  for each row execute function public.touch_updated_at();

-- Users may edit their own profile text, never their role or balance.
create or replace function public.guard_profile()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_admin() then
    new.role = old.role;
    new.credits_balance = old.credits_balance;
    new.email = old.email;
  end if;
  return new;
end $$;
drop trigger if exists profiles_guard on public.profiles;
create trigger profiles_guard before update on public.profiles
  for each row execute function public.guard_profile();

-- Auto-create profile + signup bonus when a user signs up.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_username text;
  v_bonus integer;
begin
  v_username := lower(regexp_replace(
    coalesce(new.raw_user_meta_data->>'username', split_part(new.email,'@',1)),
    '[^a-zA-Z0-9_]', '_', 'g'));
  if exists (select 1 from public.profiles where username = v_username) then
    v_username := v_username || '_' || substr(new.id::text, 1, 6);
  end if;
  select signup_bonus into v_bonus from public.platform_settings where id = 1;
  insert into public.profiles (id, username, email, credits_balance)
  values (new.id, v_username, new.email, coalesce(v_bonus, 20));
  insert into public.credit_ledger (user_id, amount, reason, admin_note)
  values (new.id, coalesce(v_bonus, 20), 'signup_bonus', 'Welcome bonus');
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Public-safe profile view (no email, no balance).
create or replace view public.public_profiles as
  select id, username, avatar_url, bio, created_at from public.profiles;

-- ---------- Unique views / likes ----------
create or replace function public.increment_media_view(p_media_id uuid, p_viewer_key text)
returns bigint language plpgsql security definer set search_path = public as $$
declare v_inserted integer; v_count bigint;
begin
  if p_viewer_key is null or length(p_viewer_key) < 8 then
    raise exception 'invalid viewer key';
  end if;
  if not exists (select 1 from public.media_items
                 where id = p_media_id and status = 'published' and visibility = 'public') then
    raise exception 'media not found';
  end if;
  insert into public.media_views (media_id, viewer_key)
  values (p_media_id, p_viewer_key) on conflict do nothing;
  get diagnostics v_inserted = row_count;
  if v_inserted > 0 then
    update public.media_items set views_count = views_count + 1
    where id = p_media_id returning views_count into v_count;
  else
    select views_count into v_count from public.media_items where id = p_media_id;
  end if;
  return v_count;
end $$;

create or replace function public.toggle_media_like(p_media_id uuid)
returns table (liked boolean, likes_count bigint)
language plpgsql security definer set search_path = public as $$
declare v_deleted integer;
begin
  if auth.uid() is null then raise exception 'login required'; end if;
  delete from public.media_likes where media_id = p_media_id and user_id = auth.uid();
  get diagnostics v_deleted = row_count;
  if v_deleted > 0 then
    update public.media_items m set likes_count = greatest(m.likes_count - 1, 0)
    where m.id = p_media_id returning false, m.likes_count into liked, likes_count;
  else
    insert into public.media_likes (media_id, user_id) values (p_media_id, auth.uid());
    update public.media_items m set likes_count = m.likes_count + 1
    where m.id = p_media_id returning true, m.likes_count into liked, likes_count;
  end if;
  return next;
end $$;

-- ---------- Atomic remix job: resolve 3-slot fallback + deduct credits ----------
create or replace function public.create_remix_job(
  p_template_id uuid,
  p_subject_path text default null,
  p_background_path text default null,
  p_style_path text default null,
  p_user_prompt text default null,
  p_aspect_ratio text default null,
  p_duration_seconds integer default null
) returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_template public.media_items%rowtype;
  v_settings public.platform_settings%rowtype;
  v_cost integer;
  v_balance integer;
  v_final_prompt text;
  v_job_id uuid;
begin
  if auth.uid() is null then raise exception 'login required'; end if;
  select * into v_template from public.media_items where id = p_template_id;
  if not found or v_template.status <> 'published'
     or (v_template.visibility <> 'public' and v_template.creator_id <> auth.uid()
         and not public.is_admin()) then
    raise exception 'template not available';
  end if;
  select * into v_settings from public.platform_settings where id = 1;
  if v_template.media_type = 'image' then
    v_cost := v_settings.image_remix_cost;
  elsif coalesce(p_duration_seconds, 5) = 10 then
    v_cost := v_settings.video_10s_cost;
  else
    v_cost := v_settings.video_5s_cost;
  end if;

  select credits_balance into v_balance from public.profiles
  where id = auth.uid() for update;
  if v_balance is null then raise exception 'profile not found'; end if;
  if v_balance < v_cost then raise exception 'insufficient credits'; end if;

  v_final_prompt := case
    when p_user_prompt is null or btrim(p_user_prompt) = ''
      then v_template.default_prompt
    else v_template.default_prompt || E'\nUser instructions (priority): ' || btrim(p_user_prompt)
  end;

  insert into public.remix_jobs (
    user_id, template_id, media_type, subject_path, background_path, style_path,
    user_prompt, aspect_ratio, duration_seconds, resolved_payload, credits_cost)
  values (
    auth.uid(), p_template_id, v_template.media_type,
    p_subject_path, p_background_path, p_style_path,
    nullif(btrim(coalesce(p_user_prompt,'')), ''),
    p_aspect_ratio, p_duration_seconds,
    jsonb_build_object(
      'reference_path', v_template.storage_path,
      'subject_path', p_subject_path,
      'keep_template_subject', p_subject_path is null,
      'background_path', p_background_path,
      'keep_template_background', p_background_path is null,
      'style_path', p_style_path,
      'keep_template_style', p_style_path is null,
      'final_prompt', v_final_prompt),
    v_cost)
  returning id into v_job_id;

  update public.profiles set credits_balance = credits_balance - v_cost
  where id = auth.uid();
  insert into public.credit_ledger (user_id, amount, reason, reference_id)
  values (auth.uid(), -v_cost, 'remix_spend', v_job_id);
  return v_job_id;
end $$;

-- Called only by the AI worker (service role): complete or fail + refund.
create or replace function public.complete_remix_job(p_job_id uuid, p_output_path text)
returns void language plpgsql security definer set search_path = public as $$
declare v_template uuid;
begin
  update public.remix_jobs
  set status = 'completed', output_path = p_output_path, completed_at = now()
  where id = p_job_id and status in ('queued','processing')
  returning template_id into v_template;
  if v_template is not null then
    update public.media_items set remix_count = remix_count + 1 where id = v_template;
  end if;
end $$;

create or replace function public.fail_remix_job(p_job_id uuid, p_error text)
returns void language plpgsql security definer set search_path = public as $$
declare v_job public.remix_jobs%rowtype;
begin
  select * into v_job from public.remix_jobs where id = p_job_id for update;
  if not found or v_job.status in ('completed','failed') then return; end if;
  update public.remix_jobs
  set status = 'failed', error_message = p_error, completed_at = now()
  where id = p_job_id;
  update public.profiles set credits_balance = credits_balance + v_job.credits_cost
  where id = v_job.user_id;
  insert into public.credit_ledger (user_id, amount, reason, reference_id, admin_note)
  values (v_job.user_id, v_job.credits_cost, 'remix_refund', p_job_id, 'Generation failed');
end $$;

-- Admin manual credit grant (batch rewards reuse this per creator).
create or replace function public.admin_grant_credits(
  p_user_id uuid, p_amount integer, p_note text, p_reference_id uuid default null)
returns integer language plpgsql security definer set search_path = public as $$
declare v_balance integer;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  if p_amount = 0 then raise exception 'amount cannot be zero'; end if;
  update public.profiles set credits_balance = credits_balance + p_amount
  where id = p_user_id returning credits_balance into v_balance;
  if v_balance is null then raise exception 'user not found'; end if;
  insert into public.credit_ledger
    (user_id, amount, reason, reference_id, admin_note, granted_by)
  values (p_user_id, p_amount,
          case when p_amount > 0 then 'admin_reward' else 'admin_adjustment' end,
          p_reference_id, p_note, auth.uid());
  return v_balance;
end $$;

revoke execute on function public.complete_remix_job(uuid, text) from public, anon, authenticated;
revoke execute on function public.fail_remix_job(uuid, text) from public, anon, authenticated;
grant execute on function public.increment_media_view(uuid, text) to anon, authenticated;
grant execute on function public.toggle_media_like(uuid) to authenticated;
grant execute on function public.create_remix_job(uuid, text, text, text, text, text, integer) to authenticated;
grant execute on function public.admin_grant_credits(uuid, integer, text, uuid) to authenticated;

-- ---------- Row Level Security ----------
alter table public.platform_settings enable row level security;
alter table public.profiles enable row level security;
alter table public.media_items enable row level security;
alter table public.media_likes enable row level security;
alter table public.media_views enable row level security;
alter table public.remix_jobs enable row level security;
alter table public.credit_ledger enable row level security;

drop policy if exists settings_read on public.platform_settings;
create policy settings_read on public.platform_settings for select using (true);
drop policy if exists settings_admin on public.platform_settings;
create policy settings_admin on public.platform_settings for update
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists profiles_own on public.profiles;
create policy profiles_own on public.profiles for select
  using (id = auth.uid() or public.is_admin());
drop policy if exists profiles_update_own on public.profiles;
create policy profiles_update_own on public.profiles for update
  using (id = auth.uid() or public.is_admin())
  with check (id = auth.uid() or public.is_admin());

drop policy if exists media_read on public.media_items;
create policy media_read on public.media_items for select
  using ((status = 'published' and visibility = 'public')
         or creator_id = auth.uid() or public.is_admin());
drop policy if exists media_insert_own on public.media_items;
create policy media_insert_own on public.media_items for insert
  with check (creator_id = auth.uid());
drop policy if exists media_update_own on public.media_items;
create policy media_update_own on public.media_items for update
  using (creator_id = auth.uid() or public.is_admin())
  with check (creator_id = auth.uid() or public.is_admin());
drop policy if exists media_delete_own on public.media_items;
create policy media_delete_own on public.media_items for delete
  using (creator_id = auth.uid() or public.is_admin());

drop policy if exists likes_own on public.media_likes;
create policy likes_own on public.media_likes for select
  using (user_id = auth.uid() or public.is_admin());
drop policy if exists views_admin on public.media_views;
create policy views_admin on public.media_views for select using (public.is_admin());

drop policy if exists jobs_own on public.remix_jobs;
create policy jobs_own on public.remix_jobs for select
  using (user_id = auth.uid() or public.is_admin());
-- No direct insert/update policy: jobs are created by create_remix_job only.

drop policy if exists ledger_own on public.credit_ledger;
create policy ledger_own on public.credit_ledger for select
  using (user_id = auth.uid() or public.is_admin());
-- No direct insert policy: ledger rows come from the functions above.

-- ---------- Storage buckets ----------
insert into storage.buckets (id, name, public) values
  ('media-uploads', 'media-uploads', true),
  ('remix-outputs', 'remix-outputs', true),
  ('slot-uploads', 'slot-uploads', false)
on conflict (id) do nothing;

drop policy if exists media_files_read on storage.objects;
create policy media_files_read on storage.objects for select
  using (bucket_id in ('media-uploads','remix-outputs'));
drop policy if exists media_files_insert_own on storage.objects;
create policy media_files_insert_own on storage.objects for insert to authenticated
  with check (bucket_id = 'media-uploads'
              and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists media_files_update_own on storage.objects;
create policy media_files_update_own on storage.objects for update to authenticated
  using (bucket_id = 'media-uploads'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));
drop policy if exists media_files_delete_own on storage.objects;
create policy media_files_delete_own on storage.objects for delete to authenticated
  using (bucket_id = 'media-uploads'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- Private slot photos: only the owner can read/write their own folder.
drop policy if exists slot_files_own on storage.objects;
create policy slot_files_own on storage.objects for all to authenticated
  using (bucket_id = 'slot-uploads'
         and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id = 'slot-uploads'
              and (storage.foldername(name))[1] = auth.uid()::text);
-- remix-outputs writes have no user policy: only the AI worker (service role) writes.

-- Realtime status updates for remix jobs.
do $$ begin
  alter publication supabase_realtime add table public.remix_jobs;
exception when duplicate_object then null;
end $$;

-- ---------- Data API grants (RLS still decides which rows) ----------
grant usage on schema public to anon, authenticated;
grant select on public.media_items, public.platform_settings, public.public_profiles
  to anon, authenticated;
grant select, update on public.profiles to authenticated;
grant insert, update, delete on public.media_items to authenticated;
grant select on public.media_likes, public.remix_jobs, public.credit_ledger to authenticated;
grant update on public.platform_settings to authenticated;

-- Worker (service_role) needs full table access; RLS bypass alone is not enough.
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
grant execute on all functions in schema public to service_role;
