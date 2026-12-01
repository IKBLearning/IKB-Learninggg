-- =====================================================================
-- IKB Learning – FITUR EVENT
-- Kuota peserta (maks 30), nomor urut otomatis, pembayaran, status selesai,
-- poster, link Zoom rahasia, countdown, dan pengingat H-1.
--
-- Jalankan SEKALI di: Supabase > SQL Editor > New query > Run.
-- Aman dijalankan ulang. Prasyarat: setup.sql utama sudah pernah dijalankan
-- (fungsi is_admin() dan bucket "assets" harus sudah ada).
-- =====================================================================

-- ---------- 1. TABEL ----------
create table if not exists public.program_event (            -- satu baris (id = 1), BOLEH dibaca publik
  id                 int primary key default 1 check (id = 1),
  title              text not null default 'Pelatihan Optimalisasi Pemasaran',
  starts_at          timestamptz,                             -- hari-H (untuk countdown)
  ends_at            timestamptz,
  quota              int not null default 30 check (quota between 1 and 30),   -- ubah angka 30 bila ingin kuota lebih besar
  registration_open  boolean not null default true,
  poster_url         text,
  poster_path        text,
  zoom_mode          text not null default 'lunas' check (zoom_mode in ('lunas','menjelang','publik_menjelang')),
  zoom_open_minutes  int not null default 60 check (zoom_open_minutes between 0 and 1440),
  payment_info       text not null default '',
  reminder_template  text not null default $tpl$Halo {nama} (Peserta No. {nomor}),

Pengingat H-1: {judul} akan dilaksanakan besok.
Jadwal: {jadwal}
Link Zoom: {zoom}

Mohon hadir tepat waktu. Terima kasih.
{situs}$tpl$,
  cert_prefix        text not null default 'IKB-LEARNING',
  registered_count   int not null default 0,                  -- dijaga otomatis oleh trigger
  updated_at         timestamptz not null default now()
);

create table if not exists public.event_secrets (            -- RAHASIA: hanya admin yang bisa membaca (link Zoom)
  id          int primary key default 1 check (id = 1),
  zoom_url    text not null default '',
  updated_at  timestamptz not null default now()
);

create table if not exists public.registrations (            -- data pendaftar: hanya admin yang bisa membaca
  id              uuid primary key default gen_random_uuid(),
  seq             int  not null unique,                        -- nomor peserta (01..30), diisi otomatis oleh trigger
  name            text not null,
  whatsapp        text not null unique,                        -- tersimpan dalam format 62xxxxxxxxxx
  email           text,
  payment_status  text not null default 'belum' check (payment_status in ('belum','menunggu','lunas')),
  paid_at         timestamptz,
  completed       boolean not null default false,              -- sudah "Selesai Mengikuti Program"
  completed_at    timestamptz,
  reminded_at     timestamptz,                                 -- kapan pengingat H-1 terakhir dikirim admin
  note            text,
  created_at      timestamptz not null default now()
);

-- ---------- 2. FUNGSI BANTU ----------
-- Menyeragamkan nomor WhatsApp: 0812... / 812... / +62812... -> 62812...
create or replace function public.norm_wa(p text) returns text
language plpgsql immutable as $$
declare v text;
begin
  v := regexp_replace(coalesce(p, ''), '\D', '', 'g');
  if v like '0%' then
    v := '62' || substr(v, 2);
  elsif v like '8%' then
    v := '62' || v;
  end if;
  if length(v) < 10 or length(v) > 15 then
    raise exception 'NOMOR_TIDAK_VALID';
  end if;
  return v;
end $$;

-- ---------- 3. TRIGGER: PENOMORAN OTOMATIS YANG AMAN DARI BENTROK ----------
-- Semua pendaftar masuk satu per satu karena dikunci (advisory lock) selama proses,
-- lalu mengambil nomor kosong terkecil antara 1 dan kuota. Kolom seq juga UNIQUE sebagai pengaman terakhir.
create or replace function public.registrations_biu() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_quota int; v_seq int; v_count int;
begin
  new.name := btrim(coalesce(new.name, ''));
  if length(new.name) < 3 or length(new.name) > 80 then
    raise exception 'NAMA_TIDAK_VALID';
  end if;
  new.whatsapp := public.norm_wa(new.whatsapp);

  if tg_op = 'INSERT' then
    perform pg_advisory_xact_lock(hashtext('ikb_registrations'));
    select quota into v_quota from public.program_event where id = 1;
    v_quota := coalesce(v_quota, 30);
    select count(*) into v_count from public.registrations;
    if v_count >= v_quota then
      raise exception 'KUOTA_PENUH';
    end if;
    select min(g) into v_seq from generate_series(1, v_quota) g
      where not exists (select 1 from public.registrations r where r.seq = g);
    if v_seq is null then
      raise exception 'KUOTA_PENUH';
    end if;
    new.seq := v_seq;
    if new.payment_status = 'lunas' then new.paid_at := coalesce(new.paid_at, now()); end if;
    if new.completed then new.completed_at := coalesce(new.completed_at, now()); end if;
  else
    new.seq := old.seq;                                          -- nomor peserta tidak bisa diubah
    if new.payment_status = 'lunas' and old.payment_status is distinct from 'lunas' then new.paid_at := now(); end if;
    if new.payment_status <> 'lunas' then new.paid_at := null; end if;
    if new.completed and not old.completed then new.completed_at := now(); end if;
    if not new.completed then new.completed_at := null; end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_registrations_biu on public.registrations;
create trigger trg_registrations_biu before insert or update on public.registrations
  for each row execute function public.registrations_biu();

-- Jumlah pendaftar disimpan di program_event (boleh dibaca publik) agar sisa kuota tampil real-time tanpa membuka data pendaftar.
create or replace function public.registrations_count() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.program_event
     set registered_count = (select count(*) from public.registrations), updated_at = now()
   where id = 1;
  return null;
end $$;

drop trigger if exists trg_registrations_count on public.registrations;
create trigger trg_registrations_count after insert or delete on public.registrations
  for each row execute function public.registrations_count();

-- ---------- 4. FUNGSI PUBLIK (dipanggil dari website) ----------
-- Pendaftaran. Pengunjung TIDAK boleh menulis langsung ke tabel; hanya lewat fungsi ini.
create or replace function public.register_participant(p_name text, p_wa text, p_email text default null)
returns json language plpgsql security definer set search_path = public as $$
declare ev public.program_event%rowtype; v_wa text; r public.registrations%rowtype;
begin
  select * into ev from public.program_event where id = 1;
  if not found then raise exception 'EVENT_BELUM_DIATUR'; end if;
  if not ev.registration_open then raise exception 'PENDAFTARAN_DITUTUP'; end if;
  v_wa := public.norm_wa(p_wa);
  if exists (select 1 from public.registrations where whatsapp = v_wa) then
    raise exception 'NOMOR_SUDAH_TERDAFTAR';
  end if;
  insert into public.registrations (name, whatsapp, email)
  values (p_name, v_wa, nullif(left(btrim(coalesce(p_email, '')), 120), ''))
  returning * into r;
  return json_build_object('seq', r.seq, 'name', r.name, 'payment_status', r.payment_status);
end $$;

-- Cek status peserta: wajib cocok Nomor Peserta + Nomor WhatsApp. Link Zoom hanya dikirim bila aturannya terpenuhi.
create or replace function public.check_participant(p_seq int, p_wa text)
returns json language plpgsql security definer set search_path = public as $$
declare ev public.program_event%rowtype; r public.registrations%rowtype;
        v_wa text; v_zoom text := null; v_window boolean := false; v_ok boolean := false;
begin
  v_wa := public.norm_wa(p_wa);
  select * into r from public.registrations where seq = p_seq and whatsapp = v_wa;
  if not found then raise exception 'TIDAK_DITEMUKAN'; end if;
  select * into ev from public.program_event where id = 1;

  v_window := ev.starts_at is not null
    and now() >= ev.starts_at - make_interval(mins => ev.zoom_open_minutes)
    and now() <= coalesce(ev.ends_at, ev.starts_at + interval '6 hours');

  if ev.zoom_mode = 'lunas' then
    v_ok := (r.payment_status = 'lunas');
  elsif ev.zoom_mode = 'menjelang' then
    v_ok := (r.payment_status = 'lunas') and v_window;
  else
    v_ok := v_window;
  end if;

  if v_ok then
    select nullif(zoom_url, '') into v_zoom from public.event_secrets where id = 1;
  end if;

  return json_build_object(
    'seq', r.seq, 'name', r.name, 'payment_status', r.payment_status, 'completed', r.completed,
    'cert_ok', (r.payment_status = 'lunas' and r.completed),
    'zoom_url', v_zoom, 'zoom_visible', v_ok);
end $$;

-- Link Zoom untuk mode "publik_menjelang": siapa pun boleh melihatnya, tetapi hanya menjelang acara.
create or replace function public.public_zoom() returns text
language plpgsql security definer set search_path = public as $$
declare ev public.program_event%rowtype; v_zoom text;
begin
  select * into ev from public.program_event where id = 1;
  if not found or ev.zoom_mode <> 'publik_menjelang' or ev.starts_at is null then
    return null;
  end if;
  if now() < ev.starts_at - make_interval(mins => ev.zoom_open_minutes)
     or now() > coalesce(ev.ends_at, ev.starts_at + interval '6 hours') then
    return null;
  end if;
  select nullif(zoom_url, '') into v_zoom from public.event_secrets where id = 1;
  return v_zoom;
end $$;

-- ---------- 5. KEAMANAN (Row Level Security) ----------
alter table public.program_event  enable row level security;
alter table public.event_secrets  enable row level security;
alter table public.registrations  enable row level security;

drop policy if exists event_read on public.program_event;
create policy event_read on public.program_event for select to anon, authenticated using (true);
drop policy if exists event_insert on public.program_event;
create policy event_insert on public.program_event for insert to authenticated with check (public.is_admin());
drop policy if exists event_update on public.program_event;
create policy event_update on public.program_event for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists secrets_all on public.event_secrets;
create policy secrets_all on public.event_secrets for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists registrations_all on public.registrations;
create policy registrations_all on public.registrations for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- Izin akses Data API
revoke all on public.registrations from anon;
revoke all on public.event_secrets from anon;
grant select on public.program_event to anon;
grant select, insert, update, delete on public.program_event, public.event_secrets, public.registrations to authenticated;
grant execute on function public.register_participant(text, text, text) to anon, authenticated;
grant execute on function public.check_participant(int, text) to anon, authenticated;
grant execute on function public.public_zoom() to anon, authenticated;

-- ---------- 6. REALTIME ----------
do $$ begin
  begin alter publication supabase_realtime add table public.program_event; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.registrations; exception when duplicate_object then null; end;
end $$;

-- ---------- 7. DATA AWAL ----------
insert into public.program_event (id) values (1) on conflict (id) do nothing;
insert into public.event_secrets (id) values (1) on conflict (id) do nothing;
update public.program_event set registered_count = (select count(*) from public.registrations) where id = 1;
