-- =====================================================================
-- LarisPOS: supabase.sql
-- Skema database lengkap untuk LarisPOS di Supabase (PostgreSQL).
--
-- Cara pakai: buat project baru di Supabase, buka SQL Editor, lalu
-- jalankan file ini SEKALI pada project kosong. File ini berisi
-- seluruh skema (tabel, RLS, fungsi, trigger) sampai migrasi
-- terakhir, termasuk data contoh 12 produk. Jangan dijalankan dua
-- kali pada project yang sama.
--
-- File ini menggantikan file-file migrasi bernomor lama
-- (001_free_core.sql sampai 019_opname.sql); isinya digabung di
-- bawah ini tanpa perubahan, masing-masing dengan penanda bagian.
-- Setup Pro (modul bon dan piutang) tidak ada di sini; modul itu
-- hidup di repo privat LarisPOS Pro.
-- =====================================================================

-- =====================================================================
-- Bagian 1 dari 14: 001_free_core.sql
-- Skema inti: tabel profiles, kategori, produk, transaksi,
-- item_transaksi, log_stok; RLS; fungsi buat_transaksi().
-- =====================================================================
-- =====================================================================
-- Warung POS, 001_free_core.sql
-- Skema inti (MIT, repo publik).
--
-- Sesuai spesifikasi beku (warung-pos-spec-gratis-pro.pdf):
--   * Backend Supabase saja, tanpa Express.
--   * Checkout HANYA lewat fungsi buat_transaksi(): harga dan total
--     dihitung ulang di database, tidak pernah dipercaya dari browser.
--   * Semua tabel dilindungi Row Level Security (RLS).
--   * Tabel profiles menyiapkan peran owner/kasir sejak awal, agar
--     Pro tidak perlu mengubah core kasir.
--
-- Urutan jalankan: file ini dulu (001), lalu 002_seed_12_produk.sql.
-- Migrasi Pro (003_pro_addon.sql) HANYA ditambahkan di project Pro.
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- Helper: isi kolom updated_at otomatis.
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

-- =====================================================================
-- TABEL CORE
-- =====================================================================

-- Peran pengguna. Satu baris per akun Supabase Auth.
-- role 'owner' melihat semua data (termasuk harga beli & laba);
-- role 'kasir' fokus berjualan. Penyembunyian harga beli dari kasir
-- ditegakkan di UI + trigger sejak Tahap 2 (004).
CREATE TABLE public.profiles (
  id uuid PRIMARY KEY REFERENCES auth.users (id) ON DELETE CASCADE,
  nama text,
  role text NOT NULL DEFAULT 'kasir'
    CHECK (role IN ('owner', 'kasir')),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.kategori (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nama text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.produk (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kategori_id uuid REFERENCES public.kategori (id) ON DELETE SET NULL,
  nama text NOT NULL UNIQUE,
  satuan text NOT NULL DEFAULT 'pcs',
  -- harga_beli boleh NULL (spec: "boleh kosong, tetapi disarankan
  -- diisi agar laba dapat dihitung"). harga_jual wajib ada.
  harga_beli bigint CHECK (harga_beli IS NULL OR harga_beli >= 0),
  harga_jual bigint NOT NULL CHECK (harga_jual >= 0),
  stok integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.transaksi (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  -- NULL saat demo tanpa login; terisi auth.uid() setelah login aktif.
  kasir_id uuid REFERENCES public.profiles (id) ON DELETE SET NULL,
  -- 'bon' sudah diizinkan di CHECK sejak awal agar migrasi Pro tidak
  -- perlu ALTER TABLE core. Fungsi buat_transaksi() di core
  -- tetap MENOLAK 'bon'; baru versi Pro yang menerimanya.
  metode_bayar text NOT NULL
    CHECK (metode_bayar IN ('tunai', 'qris', 'bon')),
  total bigint NOT NULL CHECK (total >= 0),
  dibayar bigint NOT NULL DEFAULT 0 CHECK (dibayar >= 0),
  kembalian bigint NOT NULL DEFAULT 0 CHECK (kembalian >= 0)
);

CREATE TABLE public.item_transaksi (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  transaksi_id uuid NOT NULL
    REFERENCES public.transaksi (id) ON DELETE CASCADE,
  -- RESTRICT: produk yang pernah terjual tidak bisa dihapus begitu
  -- saja, supaya riwayat transaksi dan laporan tetap utuh.
  produk_id uuid NOT NULL
    REFERENCES public.produk (id) ON DELETE RESTRICT,
  qty integer NOT NULL CHECK (qty > 0),
  -- Harga DIKUNCI saat transaksi (snapshot), jadi perubahan harga
  -- jual/beli di kemudian hari tidak merusak laporan lama.
  harga_jual bigint NOT NULL CHECK (harga_jual >= 0),
  harga_beli bigint CHECK (harga_beli IS NULL OR harga_beli >= 0),
  subtotal bigint NOT NULL CHECK (subtotal >= 0)
);

CREATE TABLE public.log_stok (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  produk_id uuid NOT NULL
    REFERENCES public.produk (id) ON DELETE CASCADE,
  transaksi_id uuid REFERENCES public.transaksi (id) ON DELETE SET NULL,
  -- Negatif untuk penjualan, positif untuk restock/koreksi.
  perubahan integer NOT NULL,
  stok_sebelum integer NOT NULL,
  stok_sesudah integer NOT NULL,
  alasan text NOT NULL DEFAULT 'penjualan',
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Trigger updated_at untuk produk.
CREATE TRIGGER trg_produk_updated_at
  BEFORE UPDATE ON public.produk
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Indeks untuk pencarian kasir dan laporan.
CREATE INDEX idx_produk_kategori ON public.produk (kategori_id);
CREATE INDEX idx_produk_nama ON public.produk (nama);
CREATE INDEX idx_transaksi_created_at ON public.transaksi (created_at DESC);
CREATE INDEX idx_item_transaksi_transaksi ON public.item_transaksi (transaksi_id);
CREATE INDEX idx_item_transaksi_produk ON public.item_transaksi (produk_id);
CREATE INDEX idx_log_stok_produk ON public.log_stok (produk_id);
CREATE INDEX idx_log_stok_created_at ON public.log_stok (created_at DESC);

-- ---------------------------------------------------------------------
-- Helper: peran pengguna yang sedang login (dibaca dari profiles).
-- SECURITY DEFINER agar bisa dibaca di dalam policy RLS tanpa
-- rekursi (policy profiles sendiri memakai fungsi ini).
-- Mengembalikan NULL bila belum login (demo anon).
-- Didefinisikan SETELAH tabel profiles dibuat: fungsi LANGUAGE sql
-- divalidasi saat dibuat, jadi tabelnya harus sudah ada.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.role_saya()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT role FROM public.profiles WHERE id = auth.uid();
$$;

-- =====================================================================
-- ROW LEVEL SECURITY, aktif di SEMUA tabel core.
-- =====================================================================
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kategori ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.produk ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.transaksi ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.item_transaksi ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.log_stok ENABLE ROW LEVEL SECURITY;

-- profiles: tiap pengguna mengelola profilnya sendiri; owner membaca
-- dan mengubah semua profil. Tidak ada policy DELETE: penghapusan
-- akun hanya lewat Dashboard / service_role (bukan dari frontend).
CREATE POLICY "pengguna baca profil sendiri"
  ON public.profiles FOR SELECT
  USING (id = auth.uid());
CREATE POLICY "owner baca semua profil"
  ON public.profiles FOR SELECT
  USING (public.role_saya() = 'owner');
CREATE POLICY "pengguna buat profil sendiri"
  ON public.profiles FOR INSERT
  WITH CHECK (id = auth.uid());
CREATE POLICY "pengguna ubah profil sendiri"
  ON public.profiles FOR UPDATE
  USING (id = auth.uid());
CREATE POLICY "owner ubah semua profil"
  ON public.profiles FOR UPDATE
  USING (public.role_saya() = 'owner');

-- kategori & produk: siapa pun (termasuk demo anon) boleh MEMBACA,
-- karena halaman kasir harus jalan tanpa login di Tahap 1.
-- CATATAN DEMO: SELECT anon pada produk ikut mengekspos harga_beli.
-- Akses anon ini dicabut di 004 (Tahap 2) begitu halaman login tayang.
CREATE POLICY "semua baca kategori"
  ON public.kategori FOR SELECT USING (true);
CREATE POLICY "semua baca produk"
  ON public.produk FOR SELECT USING (true);
-- Tulis kategori/produk hanya untuk pengguna login. Pemisahan
-- owner/kasir di UI + trigger ditegakkan sejak Tahap 2 (004).
CREATE POLICY "pengguna login kelola kategori"
  ON public.kategori FOR ALL TO authenticated
  USING (true) WITH CHECK (true);
CREATE POLICY "pengguna login kelola produk"
  ON public.produk FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

-- transaksi, item_transaksi, log_stok: TIDAK ADA policy INSERT /
-- UPDATE / DELETE. Penulisan langsung lewat API DITOLAK; satu-satunya
-- jalan masuk adalah fungsi buat_transaksi() (SECURITY DEFINER,
-- melewati RLS), jadi stok dan total tidak bisa dimanipulasi dari
-- browser.
-- DEMO SEMENTARA (Tahap 1): anon boleh SELECT riwayat agar halaman
-- Kasir/Laporan bisa dicoba tanpa login. CABUT di Tahap 2 bersamaan
-- dengan pencabutan grant anon ke buat_transaksi(), lihat catatan
-- di bawah fungsi.
CREATE POLICY "demo baca transaksi"
  ON public.transaksi FOR SELECT USING (true);
CREATE POLICY "demo baca item transaksi"
  ON public.item_transaksi FOR SELECT USING (true);
CREATE POLICY "demo baca log stok"
  ON public.log_stok FOR SELECT USING (true);

-- =====================================================================
-- FUNGSI CHECKOUT ATOMIK, buat_transaksi()
-- =====================================================================
-- Satu-satunya cara membuat transaksi. Semua langkah berjalan dalam
-- satu transaksi database: bila satu langkah gagal (mis. stok kurang),
-- SEMUA dibatalkan, tidak ada transaksi setengah jadi.
--
-- Input dari browser HANYA: daftar {produk_id, qty}, metode bayar,
-- dan uang dibayar. Harga satuan, subtotal, dan total DIHITUNG ULANG
-- dari tabel produk, nilai apa pun yang dikirim browser diabaikan.
--
-- Parameter:
--   p_items         jsonb array: [{"produk_id": "...", "qty": 2}, ...]
--   p_metode_bayar  'tunai' | 'qris' di core ('bon' ditolak di sini,
--                   baru diterima setelah migrasi Pro 003).
--   p_dibayar       uang tunai dari pembeli (diabaikan untuk QRIS:
--                   otomatis = total, kembalian 0).
--   p_pelanggan_id  hanya dipakai Pro (Bon). Di core harus NULL.
--   p_allow_minus   false di kasir online (stok kurang = transaksi
--                   ditolak). true HANYA untuk sinkronisasi antrean
--                   offline Pro: transaksi tidak pernah gagal saat
--                   sync, stok boleh menjadi minus + tanda restock.
--
-- Mengembalikan jsonb: {transaksi_id, total, dibayar, kembalian,
-- metode_bayar, piutang_id (null di core)}.
-- =====================================================================
CREATE OR REPLACE FUNCTION public.buat_transaksi(
  p_items jsonb,
  p_metode_bayar text,
  p_dibayar bigint DEFAULT 0,
  p_pelanggan_id uuid DEFAULT NULL,
  p_allow_minus boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_transaksi_id uuid;
  v_total bigint := 0;
  v_kembalian bigint := 0;
  v_dibayar bigint := COALESCE(p_dibayar, 0);
  v_row record;
  v_nama text;
  v_harga_jual bigint;
  v_harga_beli bigint;
  v_stok integer;
  v_stok_sesudah integer;
BEGIN
  -- 1. Validasi metode bayar (core: hanya Tunai dan QRIS).
  IF p_metode_bayar NOT IN ('tunai', 'qris') THEN
    RAISE EXCEPTION 'Metode bayar "%" tidak tersedia di core (Bon hanya di modul Pro).',
      p_metode_bayar;
  END IF;
  IF p_pelanggan_id IS NOT NULL THEN
    RAISE EXCEPTION 'Pembayaran Bon hanya tersedia di versi Pro.';
  END IF;

  -- 2. Validasi keranjang tidak kosong.
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
     OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Keranjang kosong.';
  END IF;

  -- 3. Gabungkan qty per produk (bila produk yang sama muncul dua
  --    kali di keranjang), simpan di tabel sementara.
  DROP TABLE IF EXISTS _bt_items;
  CREATE TEMP TABLE _bt_items (
    produk_id uuid PRIMARY KEY,
    qty integer NOT NULL,
    harga_jual bigint,
    harga_beli bigint,
    subtotal bigint
  ) ON COMMIT DROP;

  INSERT INTO _bt_items (produk_id, qty)
  SELECT produk_id, SUM(qty)
  FROM jsonb_to_recordset(p_items) AS t(produk_id uuid, qty integer)
  GROUP BY produk_id;

  IF EXISTS (SELECT 1 FROM _bt_items WHERE qty IS NULL OR qty <= 0) THEN
    RAISE EXCEPTION 'Jumlah (qty) harus lebih dari 0 untuk semua item.';
  END IF;

  -- 4. Kunci baris produk (FOR UPDATE) agar dua kasir tidak menjual
  --    stok terakhir secara bersamaan, lalu hitung total dari harga
  --    DI DATABASE, bukan dari browser.
  FOR v_row IN SELECT produk_id, qty FROM _bt_items LOOP
    SELECT p.nama, p.harga_jual, p.harga_beli, p.stok
      INTO v_nama, v_harga_jual, v_harga_beli, v_stok
      FROM public.produk p
     WHERE p.id = v_row.produk_id
     FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Produk tidak ditemukan: %', v_row.produk_id;
    END IF;

    IF v_stok < v_row.qty AND NOT p_allow_minus THEN
      RAISE EXCEPTION 'Stok "%" tidak cukup (sisa %, diminta %).',
        v_nama, v_stok, v_row.qty;
    END IF;

    UPDATE _bt_items
       SET harga_jual = v_harga_jual,
           harga_beli = v_harga_beli,
           subtotal = v_harga_jual * v_row.qty
     WHERE produk_id = v_row.produk_id;

    v_total := v_total + v_harga_jual * v_row.qty;
  END LOOP;

  -- 5. Validasi pembayaran.
  IF p_metode_bayar = 'tunai' THEN
    IF v_dibayar < v_total THEN
      RAISE EXCEPTION 'Uang dibayar (Rp%) kurang dari total (Rp%).',
        v_dibayar, v_total;
    END IF;
    v_kembalian := v_dibayar - v_total;
  ELSE -- qris: tidak ada kembalian; dibayar dianggap pas sebesar total.
    v_dibayar := v_total;
    v_kembalian := 0;
  END IF;

  -- 6. Simpan transaksi + item (harga sudah dikunci di langkah 4).
  INSERT INTO public.transaksi
    (kasir_id, metode_bayar, total, dibayar, kembalian)
  VALUES (auth.uid(), p_metode_bayar, v_total, v_dibayar, v_kembalian)
  RETURNING id INTO v_transaksi_id;

  INSERT INTO public.item_transaksi
    (transaksi_id, produk_id, qty, harga_jual, harga_beli, subtotal)
  SELECT v_transaksi_id, produk_id, qty, harga_jual, harga_beli, subtotal
    FROM _bt_items;

  -- 7. Kurangi stok dan tulis log stok per item.
  FOR v_row IN SELECT produk_id, qty FROM _bt_items LOOP
    UPDATE public.produk
       SET stok = stok - v_row.qty,
           updated_at = now()
     WHERE id = v_row.produk_id
    RETURNING stok INTO v_stok_sesudah;

    INSERT INTO public.log_stok
      (produk_id, transaksi_id, perubahan, stok_sebelum, stok_sesudah, alasan)
    VALUES (v_row.produk_id, v_transaksi_id, -v_row.qty,
            v_stok_sesudah + v_row.qty, v_stok_sesudah, 'penjualan');
  END LOOP;

  RETURN jsonb_build_object(
    'transaksi_id', v_transaksi_id,
    'total', v_total,
    'dibayar', v_dibayar,
    'kembalian', v_kembalian,
    'metode_bayar', p_metode_bayar,
    'piutang_id', NULL
  );
END;
$$;

-- ---------------------------------------------------------------------
-- GRANT SEMENTARA UNTUK DEMO TANPA LOGIN (Tahap 1).
-- Per spec: "Untuk demo awal, peran anon masih diizinkan memanggil
-- buat_transaksi() agar kasir dapat dicoba tanpa login. Izin ini
-- bersifat sementara dan dicabut setelah login kasir aktif pada
-- Tahap 2 roadmap."
--
-- CABUT di Tahap 2 dengan menjalankan 004_tahap2_auth.sql (mencabut
-- dari anon DAN PUBLIC, Postgres memberi EXECUTE ke PUBLIC secara
-- default, jadi mencabut dari anon saja tidak cukup) dan pada saat
-- yang sama mengganti policy SELECT "demo baca ..." di atas menjadi
-- TO authenticated.
-- ---------------------------------------------------------------------
GRANT EXECUTE ON FUNCTION
  public.buat_transaksi(jsonb, text, bigint, uuid, boolean)
  TO anon, authenticated;

-- Helper role_saya() juga perlu bisa dipanggil dari policy untuk
-- peran anon/authenticated (fungsi SECURITY DEFINER tetap butuh
-- EXECUTE grant agar bisa dieksekusi dari policy).
GRANT EXECUTE ON FUNCTION public.role_saya() TO anon, authenticated;

-- =====================================================================
-- Bagian 2 dari 14: 002_seed_12_produk.sql
-- Data contoh: 12 produk warung.
-- =====================================================================
-- =====================================================================
-- Warung POS, 002_seed_12_produk.sql
-- Data awal: 12 produk warung kelontong yang realistis,
-- tersebar di 4 kategori. Dijalankan SETELAH 001_free_core.sql.
--
-- Harga dalam Rupiah (kolom bigint, tanpa desimal). Harga beli
-- disarankan diisi agar laporan laba kasar bisa dihitung (spec).
-- Idempotent: aman dijalankan ulang (ON CONFLICT DO NOTHING).
-- =====================================================================

-- ---------------------------------------------------------------------
-- Kategori
-- ---------------------------------------------------------------------
INSERT INTO public.kategori (nama) VALUES
  ('Sembako'),
  ('Minuman'),
  ('Makanan Ringan'),
  ('Perawatan & Rumah Tangga')
ON CONFLICT (nama) DO NOTHING;

-- ---------------------------------------------------------------------
-- Produk (12)
-- harga_beli / harga_jual / stok awal realistis untuk warung kelontong.
-- ---------------------------------------------------------------------
INSERT INTO public.produk (kategori_id, nama, satuan, harga_beli, harga_jual, stok)
SELECT k.id, p.nama, p.satuan, p.harga_beli, p.harga_jual, p.stok
FROM public.kategori k
JOIN (VALUES
  -- Sembako (5)
  ('Sembako', 'Beras Premium 5 kg',        'karung', 58000, 65000, 20),
  ('Sembako', 'Minyak Goreng 1 Liter',     'botol',  17500, 20000, 24),
  ('Sembako', 'Gula Pasir 1 kg',           'kg',     15500, 17500, 30),
  ('Sembako', 'Telur Ayam 1 kg',           'kg',     26000, 29000, 15),
  ('Sembako', 'Mie Instan Goreng',         'bungkus', 2600,  3500,  60),
  -- Minuman (3)
  ('Minuman', 'Kopi Sachet',               'sachet', 900,   1500,  100),
  ('Minuman', 'Air Mineral 600 ml',        'botol',  2200,  3000,  48),
  ('Minuman', 'Susu Kental Manis 370 g',   'kaleng', 11000, 13500, 24),
  -- Makanan Ringan (2)
  ('Makanan Ringan', 'Biskuit Kelapa',     'bungkus', 4500, 6000,  30),
  ('Makanan Ringan', 'Keripik Singkong',   'bungkus', 6000, 8000,  25),
  -- Perawatan & Rumah Tangga (2)
  ('Perawatan & Rumah Tangga', 'Sabun Mandi Batang', 'pcs', 3200, 4500, 36),
  ('Perawatan & Rumah Tangga', 'Deterjen Bubuk 800 g', 'bungkus', 14000, 17000, 18)
) AS p(kategori, nama, satuan, harga_beli, harga_jual, stok)
  ON k.nama = p.kategori
ON CONFLICT (nama) DO NOTHING;

-- Cek hasil (opsional, tampil di SQL Editor):
-- SELECT k.nama AS kategori, pr.nama, pr.satuan, pr.harga_beli,
--        pr.harga_jual, pr.stok
-- FROM public.produk pr JOIN public.kategori k ON k.id = pr.kategori_id
-- ORDER BY k.nama, pr.nama;

-- =====================================================================
-- Bagian 3 dari 14: 004_tahap2_auth.sql
-- Login dan peran owner/kasir; profil otomatis saat signup;
-- akses anon dicabut.
-- =====================================================================
-- =====================================================================
-- Warung POS, 004_tahap2_auth.sql
-- Tahap 2: login + peran owner/kasir (repo publik).
--
-- PENTING, URUTAN PENERAPAN: jalankan file ini SETELAH frontend
-- Tahap 2 (dengan halaman login) sudah tayang di Vercel. Migrasi ini
-- mencabut akses anon: tanpa login, kasir/laporan tidak bisa dipakai.
-- Menjalankannya sebelum frontend login tayang akan mematikan demo.
--
-- Isi:
--   1. Trigger pembuatan profil otomatis saat akun Auth dibuat:
--      akun PERTAMA menjadi owner, akun berikutnya menjadi kasir.
--      Akun Auth yang sudah ada sebelum migrasi ini ikut dibuatkan
--      profilnya (backfill, akun tertua menjadi owner bila belum
--      ada owner).
--   2. Penjaga peran: hanya owner yang boleh mengubah role, dan
--      owner terakhir tidak boleh diturunkan menjadi kasir.
--   3. Penjaga harga beli: hanya owner yang boleh mengisi/mengubah
--      harga_beli produk. Kasir tetap bisa mengelola produk lain
--      (nama, harga jual, stok) dan berjualan seperti biasa.
--   4. RLS: baca kategori/produk/transaksi/item/log hanya untuk
--      pengguna login (akses anon Tahap 1 dicabut); pembuatan profil
--      hanya lewat trigger (policy INSERT profil dihapus).
--   5. REVOKE EXECUTE buat_transaksi() FROM anon, mencabut grant
--      sementara Tahap 1 (lihat 001). Checkout hanya untuk pengguna
--      login.
--
-- Catatan keamanan: penyembunyian harga_beli dari kasir ditegakkan
-- di UI + trigger tulis ini. SELECT harga_beli lewat API langsung
-- masih bisa dilakukan akun login mana pun (Postgres tidak bisa
-- membedakan owner/kasir di level kolom karena keduanya memakai
-- peran database 'authenticated' yang sama). Untuk warung kecil ini
-- sudah memadai; pemisahan kolom penuh ada di roadmap Pro.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Profil otomatis saat signup.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_nama text;
BEGIN
  -- Akun pertama (belum ada owner) menjadi owner; sisanya kasir.
  IF EXISTS (SELECT 1 FROM public.profiles WHERE role = 'owner') THEN
    v_role := 'kasir';
  ELSE
    v_role := 'owner';
  END IF;
  v_nama := NEW.raw_user_meta_data ->> 'nama';
  INSERT INTO public.profiles (id, nama, role)
  VALUES (NEW.id, NULLIF(v_nama, ''), v_role)
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_auth_users_profil ON auth.users;
CREATE TRIGGER trg_auth_users_profil
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- Backfill: akun Auth yang sudah ada sebelum migrasi ini (misalnya
-- dibuat sebelum trigger di atas ada) dibuatkan profilnya. Akun
-- tertua menjadi owner bila belum ada owner sama sekali.
INSERT INTO public.profiles (id, nama, role)
SELECT
  u.id,
  NULLIF(u.raw_user_meta_data ->> 'nama', ''),
  CASE
    WHEN ROW_NUMBER() OVER (ORDER BY u.created_at) = 1
     AND NOT EXISTS (SELECT 1 FROM public.profiles WHERE role = 'owner')
    THEN 'owner'
    ELSE 'kasir'
  END
FROM auth.users u
WHERE NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = u.id);

-- ---------------------------------------------------------------------
-- 2. Penjaga peran di profiles.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.jaga_peran_profil()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Hanya berlaku untuk perubahan lewat API (ada JWT). Perubahan
  -- langsung dari Dashboard / service_role (auth.uid() NULL)
  -- tidak dibatasi trigger ini.
  IF auth.uid() IS NULL THEN
    RETURN NEW;
  END IF;
  IF OLD.role IS DISTINCT FROM NEW.role THEN
    -- Hanya owner yang boleh mengubah role siapa pun (termasuk
    -- role-nya sendiri). Tanpa ini, kasir bisa mengangkat dirinya
    -- sendiri menjadi owner lewat policy "pengguna ubah profil
    -- sendiri" di 001.
    IF public.role_saya() IS DISTINCT FROM 'owner' THEN
      RAISE EXCEPTION 'Hanya owner yang boleh mengubah peran pengguna.';
    END IF;
    -- Owner terakhir tidak boleh diturunkan menjadi kasir.
    IF OLD.role = 'owner' AND NEW.role = 'kasir' AND NOT EXISTS (
      SELECT 1 FROM public.profiles
      WHERE role = 'owner' AND id <> OLD.id
    ) THEN
      RAISE EXCEPTION 'Owner terakhir tidak boleh diubah menjadi kasir.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_profiles_jaga_peran ON public.profiles;
CREATE TRIGGER trg_profiles_jaga_peran
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.jaga_peran_profil();

-- ---------------------------------------------------------------------
-- 3. Penjaga harga beli di produk.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.jaga_harga_beli()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Perubahan dari Dashboard / service_role (auth.uid() NULL)
  -- tidak dibatasi. Checkout (buat_transaksi) hanya mengubah stok,
  -- harga_beli tidak berubah, jadi tidak terpengaruh.
  IF auth.uid() IS NULL THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.harga_beli IS NOT NULL
       AND public.role_saya() IS DISTINCT FROM 'owner' THEN
      RAISE EXCEPTION 'Hanya owner yang boleh mengisi harga beli.';
    END IF;
  ELSIF TG_OP = 'UPDATE' THEN
    IF OLD.harga_beli IS DISTINCT FROM NEW.harga_beli
       AND public.role_saya() IS DISTINCT FROM 'owner' THEN
      RAISE EXCEPTION 'Hanya owner yang boleh mengubah harga beli.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_produk_jaga_harga_beli ON public.produk;
CREATE TRIGGER trg_produk_jaga_harga_beli
  BEFORE INSERT OR UPDATE ON public.produk
  FOR EACH ROW EXECUTE FUNCTION public.jaga_harga_beli();

-- ---------------------------------------------------------------------
-- 4. RLS: cabut akses baca anon (Tahap 1), hanya pengguna login.
-- ---------------------------------------------------------------------
DROP POLICY IF EXISTS "semua baca kategori" ON public.kategori;
CREATE POLICY "pengguna login baca kategori"
  ON public.kategori FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "semua baca produk" ON public.produk;
CREATE POLICY "pengguna login baca produk"
  ON public.produk FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "demo baca transaksi" ON public.transaksi;
CREATE POLICY "pengguna login baca transaksi"
  ON public.transaksi FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "demo baca item transaksi" ON public.item_transaksi;
CREATE POLICY "pengguna login baca item transaksi"
  ON public.item_transaksi FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "demo baca log stok" ON public.log_stok;
CREATE POLICY "pengguna login baca log stok"
  ON public.log_stok FOR SELECT TO authenticated USING (true);

-- Pembuatan profil hanya lewat trigger signup (bagian 1). Policy
-- INSERT langsung dari klien dihapus agar tidak ada yang bisa
-- menyisipkan profil dengan role 'owner' untuk dirinya sendiri.
DROP POLICY IF EXISTS "pengguna buat profil sendiri" ON public.profiles;

-- ---------------------------------------------------------------------
-- 5. Cabut grant anon ke buat_transaksi() (grant sementara Tahap 1).
-- Postgres memberikan EXECUTE ke PUBLIC secara default saat fungsi
-- dibuat, dan anon termasuk PUBLIC, jadi mencabut dari anon saja
-- TIDAK cukup; PUBLIC harus dicabut juga. Grant eksplisit ke
-- authenticated (dari 001) tetap berlaku.
-- ---------------------------------------------------------------------
REVOKE EXECUTE ON FUNCTION
  public.buat_transaksi(jsonb, text, bigint, uuid, boolean)
  FROM anon, PUBLIC;

-- =====================================================================
-- Bagian 4 dari 14: 006_satuan.sql
-- Tabel master satuan produk.
-- =====================================================================
-- =====================================================================
-- Warung POS, 006_satuan.sql
-- Tabel master satuan produk (core, repo publik).
--
-- Sebelum migrasi ini, satuan hanya teks bebas di produk.satuan
-- (diketik manual di form produk). Mulai sekarang daftar satuan
-- dikelola lewat CRUD di tab Satuan halaman Produk, dan form produk
-- memilih dari daftar itu.
--
-- Kolom produk.satuan TETAP teks, bukan foreign key:
--   * Menghapus satuan dari daftar tidak merusak produk lama,
--     produk tetap menampilkan satuannya.
--   * Mengubah nama satuan memperbarui produk yang memakai nama
--     lama (dilakukan aplikasi saat menyimpan).
--
-- Seed awal diambil dari satuan yang sudah dipakai produk saat ini.
-- =====================================================================

CREATE TABLE public.satuan (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nama text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.satuan (nama)
SELECT DISTINCT satuan FROM public.produk
ON CONFLICT (nama) DO NOTHING;

ALTER TABLE public.satuan ENABLE ROW LEVEL SECURITY;

-- Sama seperti kategori setelah 004: hanya pengguna login.
CREATE POLICY "pengguna login baca satuan"
  ON public.satuan FOR SELECT TO authenticated USING (true);
CREATE POLICY "pengguna login kelola satuan"
  ON public.satuan FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

-- =====================================================================
-- Bagian 5 dari 14: 007_transaksi_batal.sql
-- Pembatalan transaksi: stok kembali, transaksi tetap tampil
-- di riwayat tapi tidak dihitung di laporan.
-- =====================================================================
-- =====================================================================
-- Warung POS, 007_transaksi_batal.sql
-- Pembatalan transaksi (core, repo publik).
--
-- Transaksi yang sudah dibuat kini bisa DIBATALKAN (oleh owner,
-- lewat tombol di riwayat transaksi halaman Laporan). Pembatalan
-- TIDAK menghapus baris transaksi: statusnya menjadi 'dibatalkan',
-- stok semua item dikembalikan, dan pergerakan stok dicatat di
-- log_stok dengan alasan 'batal transaksi'. Transaksi yang
-- dibatalkan tetap tampil di riwayat (dengan penanda) tapi tidak
-- dihitung di laporan, dashboard, maupun laporan mendalam Pro.
--
-- Isi:
--   1. Kolom transaksi.status ('selesai' | 'dibatalkan').
--   2. Fungsi batalkan_transaksi() (SECURITY DEFINER, atomik).
--
-- Catatan Pro: versi Pro dari batalkan_transaksi() (di migrasi
-- 008, hanya di project Pro) MENGGANTIKAN fungsi ini dengan versi
-- yang juga menangani piutang Bon: bon tanpa pembayaran ikut
-- terhapus, bon yang sudah dicicil tidak bisa dibatalkan.
-- =====================================================================

ALTER TABLE public.transaksi
  ADD COLUMN status text NOT NULL DEFAULT 'selesai'
  CHECK (status IN ('selesai', 'dibatalkan'));

CREATE OR REPLACE FUNCTION public.batalkan_transaksi(
  p_transaksi_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status text;
  v_item record;
  v_stok_sesudah integer;
BEGIN
  SELECT status INTO v_status
    FROM public.transaksi
   WHERE id = p_transaksi_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Transaksi tidak ditemukan.';
  END IF;
  IF v_status = 'dibatalkan' THEN
    RAISE EXCEPTION 'Transaksi ini sudah dibatalkan.';
  END IF;

  -- Kembalikan stok tiap item + catat di log_stok.
  FOR v_item IN
    SELECT produk_id, qty FROM public.item_transaksi
     WHERE transaksi_id = p_transaksi_id
  LOOP
    UPDATE public.produk
       SET stok = stok + v_item.qty,
           updated_at = now()
     WHERE id = v_item.produk_id
    RETURNING stok INTO v_stok_sesudah;

    IF FOUND THEN
      INSERT INTO public.log_stok
        (produk_id, transaksi_id, perubahan, stok_sebelum, stok_sesudah, alasan)
      VALUES (v_item.produk_id, p_transaksi_id, v_item.qty,
              v_stok_sesudah - v_item.qty, v_stok_sesudah,
              'batal transaksi');
    END IF;
  END LOOP;

  UPDATE public.transaksi
     SET status = 'dibatalkan'
   WHERE id = p_transaksi_id;
END;
$$;

-- Sama seperti buat_transaksi(): cabut dari anon DAN PUBLIC
-- (Postgres memberi EXECUTE ke PUBLIC secara default).
REVOKE EXECUTE ON FUNCTION
  public.batalkan_transaksi(uuid)
  FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION
  public.batalkan_transaksi(uuid)
  TO authenticated;

-- =====================================================================
-- Bagian 6 dari 14: 009_ubah_transaksi.sql
-- Ubah transaksi dalam 24 jam setelah penjualan.
-- =====================================================================
-- =====================================================================
-- Warung POS, 009_ubah_transaksi.sql
-- Ubah transaksi (core, repo publik).
--
-- Sejak migrasi ini, transaksi juga bisa DIUBAH di core (sebelumnya
-- hanya di Pro, lihat 008). Ubah berarti: item lama dikembalikan
-- ke stok, item baru diproses seperti checkout baru (harga dihitung
-- ulang dari database, stok dicek, log_stok ditulis), lalu total,
-- dibayar, dan kembalian transaksi dihitung ulang. Metode bayar
-- TIDAK berubah. Semua dalam satu transaksi database.
--
-- Pembeda dengan Pro: di core, transaksi hanya bisa diubah dalam
-- 24 JAM setelah dibuat. Batasnya 24 jam bergulir (bukan "hari
-- kalender") supaya tidak bergantung pada zona waktu database dan
-- supaya transaksi malam masih bisa diperbaiki besok pagi. Versi
-- Pro (010) menimpa fungsi ini tanpa batas waktu dan dengan
-- penanganan piutang Bon.
--
-- Aturan:
--   * Transaksi yang sudah dibatalkan tidak bisa diubah.
--   * Transaksi lebih dari 24 jam tidak bisa diubah.
--   * Bon tidak bisa diubah di core (hanya di Pro).
-- =====================================================================

CREATE OR REPLACE FUNCTION public.ubah_transaksi(
  p_transaksi_id uuid,
  p_items jsonb,
  p_dibayar bigint DEFAULT 0
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status text;
  v_metode text;
  v_created_at timestamptz;
  v_total bigint := 0;
  v_kembalian bigint := 0;
  v_dibayar bigint := COALESCE(p_dibayar, 0);
  v_row record;
  v_nama text;
  v_harga_jual bigint;
  v_harga_beli bigint;
  v_stok integer;
  v_stok_sesudah integer;
BEGIN
  SELECT status, metode_bayar, created_at
    INTO v_status, v_metode, v_created_at
    FROM public.transaksi
   WHERE id = p_transaksi_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Transaksi tidak ditemukan.';
  END IF;
  IF v_status = 'dibatalkan' THEN
    RAISE EXCEPTION 'Transaksi yang sudah dibatalkan tidak bisa diubah.';
  END IF;
  IF v_metode = 'bon' THEN
    RAISE EXCEPTION 'Transaksi Bon hanya bisa diubah di versi Pro.';
  END IF;
  IF v_created_at < now() - interval '24 hours' THEN
    RAISE EXCEPTION 'Transaksi hanya bisa diubah dalam 24 jam setelah dibuat.';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
     OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Keranjang kosong.';
  END IF;

  -- 1. Kembalikan stok item lama + catat di log_stok.
  FOR v_row IN
    SELECT produk_id, qty FROM public.item_transaksi
     WHERE transaksi_id = p_transaksi_id
  LOOP
    UPDATE public.produk
       SET stok = stok + v_row.qty,
           updated_at = now()
     WHERE id = v_row.produk_id
    RETURNING stok INTO v_stok_sesudah;

    IF FOUND THEN
      INSERT INTO public.log_stok
        (produk_id, transaksi_id, perubahan, stok_sebelum, stok_sesudah, alasan)
      VALUES (v_row.produk_id, p_transaksi_id, v_row.qty,
              v_stok_sesudah - v_row.qty, v_stok_sesudah,
              'ubah transaksi');
    END IF;
  END LOOP;

  DELETE FROM public.item_transaksi WHERE transaksi_id = p_transaksi_id;

  -- 2. Gabungkan qty per produk (pola yang sama seperti
  --    buat_transaksi), simpan di tabel sementara.
  DROP TABLE IF EXISTS _ut_items;
  CREATE TEMP TABLE _ut_items (
    produk_id uuid PRIMARY KEY,
    qty integer NOT NULL,
    harga_jual bigint,
    harga_beli bigint,
    subtotal bigint
  ) ON COMMIT DROP;

  INSERT INTO _ut_items (produk_id, qty)
  SELECT produk_id, SUM(qty)
  FROM jsonb_to_recordset(p_items) AS t(produk_id uuid, qty integer)
  GROUP BY produk_id;

  IF EXISTS (SELECT 1 FROM _ut_items WHERE qty IS NULL OR qty <= 0) THEN
    RAISE EXCEPTION 'Jumlah (qty) harus lebih dari 0 untuk semua item.';
  END IF;

  -- 3. Kunci baris produk, cek stok (sudah termasuk stok yang baru
  --    dikembalikan di langkah 1), hitung total dari harga database.
  FOR v_row IN SELECT produk_id, qty FROM _ut_items LOOP
    SELECT p.nama, p.harga_jual, p.harga_beli, p.stok
      INTO v_nama, v_harga_jual, v_harga_beli, v_stok
      FROM public.produk p
     WHERE p.id = v_row.produk_id
     FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Produk tidak ditemukan: %', v_row.produk_id;
    END IF;

    IF v_stok < v_row.qty THEN
      RAISE EXCEPTION 'Stok "%" tidak cukup (sisa %, diminta %).',
        v_nama, v_stok, v_row.qty;
    END IF;

    UPDATE _ut_items
       SET harga_jual = v_harga_jual,
           harga_beli = v_harga_beli,
           subtotal = v_harga_jual * v_row.qty
     WHERE produk_id = v_row.produk_id;

    v_total := v_total + v_harga_jual * v_row.qty;
  END LOOP;

  -- 4. Validasi pembayaran (metode tidak berubah).
  IF v_metode = 'tunai' THEN
    IF v_dibayar < v_total THEN
      RAISE EXCEPTION 'Uang dibayar (Rp%) kurang dari total (Rp%).',
        v_dibayar, v_total;
    END IF;
    v_kembalian := v_dibayar - v_total;
  ELSE -- qris: tidak ada kembalian; dibayar dianggap pas sebesar total.
    v_dibayar := v_total;
    v_kembalian := 0;
  END IF;

  -- 5. Simpan item baru + kurangi stok + tulis log stok.
  INSERT INTO public.item_transaksi
    (transaksi_id, produk_id, qty, harga_jual, harga_beli, subtotal)
  SELECT p_transaksi_id, produk_id, qty, harga_jual, harga_beli, subtotal
    FROM _ut_items;

  FOR v_row IN SELECT produk_id, qty FROM _ut_items LOOP
    UPDATE public.produk
       SET stok = stok - v_row.qty,
           updated_at = now()
     WHERE id = v_row.produk_id
    RETURNING stok INTO v_stok_sesudah;

    INSERT INTO public.log_stok
      (produk_id, transaksi_id, perubahan, stok_sebelum, stok_sesudah, alasan)
    VALUES (v_row.produk_id, p_transaksi_id, -v_row.qty,
            v_stok_sesudah + v_row.qty, v_stok_sesudah, 'ubah transaksi');
  END LOOP;

  -- 6. Perbarui total transaksi.
  UPDATE public.transaksi
     SET total = v_total,
         dibayar = v_dibayar,
         kembalian = v_kembalian
   WHERE id = p_transaksi_id;
END;
$$;

-- Sama seperti buat_transaksi(): cabut dari anon DAN PUBLIC.
REVOKE EXECUTE ON FUNCTION
  public.ubah_transaksi(uuid, jsonb, bigint)
  FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION
  public.ubah_transaksi(uuid, jsonb, bigint)
  TO authenticated;

-- =====================================================================
-- Bagian 7 dari 14: 011_tambah_email_profil.sql
-- Kolom email di tabel profiles, diisi dari data akun
-- yang sudah ada.
-- =====================================================================
-- =====================================================================
-- Warung POS, 011_tambah_email_profil.sql
-- Core: tambah kolom email ke profiles.
--
-- Halaman Pengguna selama ini hanya bisa menampilkan potongan ID acak
-- (#XXXXXXXX) di bawah nama, karena tabel profiles tidak menyimpan
-- email. Dengan kolom ini, owner bisa mengenali tiap akun lewat
-- emailnya. Trigger signup diperbarui supaya akun baru langsung
-- menyimpan emailnya, dan akun yang sudah ada di-backfill dari
-- auth.users.
-- =====================================================================

ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS email text;

-- Trigger signup ikut menyimpan email akun baru.
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_nama text;
BEGIN
  -- Akun pertama (belum ada owner) menjadi owner; sisanya kasir.
  IF EXISTS (SELECT 1 FROM public.profiles WHERE role = 'owner') THEN
    v_role := 'kasir';
  ELSE
    v_role := 'owner';
  END IF;
  v_nama := NEW.raw_user_meta_data ->> 'nama';
  INSERT INTO public.profiles (id, nama, email, role)
  VALUES (NEW.id, NULLIF(v_nama, ''), NEW.email, v_role)
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;

-- Backfill: isi email akun yang sudah ada dari auth.users.
UPDATE public.profiles p
SET email = u.email
FROM auth.users u
WHERE u.id = p.id AND p.email IS NULL;

-- =====================================================================
-- Bagian 8 dari 14: 012_sinkron_email_profil.sql
-- Trigger penyalin perubahan email dari auth.users
-- ke profiles.email.
-- =====================================================================
-- =====================================================================
-- Warung POS, 012_sinkron_email_profil.sql
-- Core: sinkronkan email profiles saat email akun Auth berubah.
--
-- Pengguna bisa mengubah emailnya sendiri lewat aplikasi
-- (supabase.auth.updateUser). Supabase baru mengubah email di
-- auth.users setelah tautan konfirmasi di email baru diklik.
-- Trigger ini menyalin email baru ke profiles.email begitu
-- perubahan itu terjadi, supaya halaman Pengguna selalu
-- menampilkan email yang benar tanpa perlu update manual.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.sinkronkan_email_profil()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF OLD.email IS DISTINCT FROM NEW.email THEN
    UPDATE public.profiles SET email = NEW.email WHERE id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_auth_users_sinkron_email ON auth.users;
CREATE TRIGGER trg_auth_users_sinkron_email
  AFTER UPDATE OF email ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.sinkronkan_email_profil();

-- =====================================================================
-- Bagian 9 dari 14: 013_tambah_stok.sql
-- Fungsi tambah_stok() untuk menambah stok dan mencatatnya
-- di log_stok.
-- =====================================================================
-- =====================================================================
-- Warung POS, 013_tambah_stok.sql
-- Core: fungsi tambah_stok() untuk restock.
--
-- Selama ini stok hanya bisa diubah lewat halaman Ubah Produk
-- (menimpa angka stok tanpa jejak) atau lewat transaksi. Fungsi
-- ini menambah stok sejumlah yang diminta dan mencatatnya di
-- log_stok (alasan 'restock' atau catatan yang diisi) dalam satu
-- transaksi atomik, supaya riwayat stok selalu lengkap. Bisa
-- dipakai owner maupun kasir; penambahan stok selalu tercatat,
-- jadi tidak ada perubahan stok tanpa jejak.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.tambah_stok(
  p_produk_id uuid,
  p_jumlah integer,
  p_alasan text DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_stok integer;
  v_baru integer;
BEGIN
  IF p_jumlah IS NULL OR p_jumlah < 1 THEN
    RAISE EXCEPTION 'Jumlah stok harus minimal 1.';
  END IF;
  SELECT stok INTO v_stok
  FROM public.produk
  WHERE id = p_produk_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Produk tidak ditemukan.';
  END IF;
  v_baru := v_stok + p_jumlah;
  UPDATE public.produk SET stok = v_baru WHERE id = p_produk_id;
  INSERT INTO public.log_stok
    (produk_id, transaksi_id, perubahan, stok_sebelum, stok_sesudah, alasan)
  VALUES
    (p_produk_id, NULL, p_jumlah, v_stok, v_baru,
     COALESCE(NULLIF(TRIM(p_alasan), ''), 'restock'));
  RETURN v_baru;
END;
$$;

-- Postgres memberi EXECUTE ke PUBLIC secara default; cabut dari
-- anon dan PUBLIC, beri hanya ke pengguna login.
REVOKE EXECUTE ON FUNCTION
  public.tambah_stok(uuid, integer, text)
  FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION
  public.tambah_stok(uuid, integer, text)
  TO authenticated;

-- =====================================================================
-- Bagian 10 dari 14: 014_batasi_kelola_produk_owner.sql
-- Kelola produk, kategori, dan satuan hanya boleh
-- dilakukan owner.
-- =====================================================================
-- =====================================================================
-- Warung POS, 014_batasi_kelola_produk_owner.sql
-- Core: hanya owner yang boleh tambah, ubah, dan hapus produk,
-- kategori, dan satuan. Kasir tetap bisa membaca ketiganya (untuk
-- berjualan) dan menambah stok lewat tambah_stok().
--
-- Latar: policy 001/006 memberi semua pengguna login akses tulis
-- penuh ke ketiga tabel ini; 004 hanya menjaga harga beli dan peran.
-- Sejak migrasi ini, tulis langsung ke ketiga tabel dibatasi owner.
-- Fungsi SECURITY DEFINER (buat_transaksi, tambah_stok,
-- batalkan_transaksi, ubah_transaksi) tidak terpengaruh karena
-- melewati RLS.
-- =====================================================================

-- Kategori: baca tetap untuk semua pengguna login (policy
-- "pengguna login baca kategori" dari 004 tidak diubah).
DROP POLICY IF EXISTS "pengguna login kelola kategori" ON public.kategori;
CREATE POLICY "owner kelola kategori"
  ON public.kategori FOR ALL TO authenticated
  USING (public.role_saya() = 'owner')
  WITH CHECK (public.role_saya() = 'owner');

-- Produk: sama. Trigger jaga_harga_beli dari 004 tetap berlaku
-- sebagai pengaman tambahan.
DROP POLICY IF EXISTS "pengguna login kelola produk" ON public.produk;
CREATE POLICY "owner kelola produk"
  ON public.produk FOR ALL TO authenticated
  USING (public.role_saya() = 'owner')
  WITH CHECK (public.role_saya() = 'owner');

-- Satuan: baca tetap untuk semua pengguna login (policy
-- "pengguna login baca satuan" dari 006 tidak diubah).
DROP POLICY IF EXISTS "pengguna login kelola satuan" ON public.satuan;
CREATE POLICY "owner kelola satuan"
  ON public.satuan FOR ALL TO authenticated
  USING (public.role_saya() = 'owner')
  WITH CHECK (public.role_saya() = 'owner');

-- =====================================================================
-- Bagian 11 dari 14: 015_ubah_email_langsung.sql
-- Fungsi ubah_email_sendiri(): ganti email langsung
-- dari Profil Saya, tanpa link konfirmasi.
-- =====================================================================
-- 015_ubah_email_langsung.sql
-- Ganti email langsung dari aplikasi, tanpa link konfirmasi.
-- Skala proyek kecil (warung kelontong): pemilik mengenal semua
-- pengguna, jadi konfirmasi email dianggap berlebihan. Fungsi ini
-- hanya mengubah email pengguna yang sedang masuk (auth.uid()),
-- menolak email yang sudah dipakai akun lain, dan membersihkan
-- permintaan ganti email yang tertunda supaya tidak menimpa
-- perubahan ini di kemudian hari. Trigger 012 tetap menyalin
-- email baru ke profiles.email.

CREATE OR REPLACE FUNCTION public.ubah_email_sendiri(p_email_baru text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Harus masuk dulu.';
  END IF;
  IF p_email_baru IS NULL OR p_email_baru !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
    RAISE EXCEPTION 'Format email tidak valid.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM auth.users
    WHERE email = p_email_baru AND id <> auth.uid()
  ) THEN
    RAISE EXCEPTION 'Email ini sudah dipakai akun lain.';
  END IF;
  UPDATE auth.users
  SET email = p_email_baru,
      email_change = '',
      email_change_token_new = '',
      email_change_token_current = '',
      email_change_sent_at = NULL,
      updated_at = now()
  WHERE id = auth.uid();
END;
$$;

REVOKE EXECUTE ON FUNCTION public.ubah_email_sendiri(text) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.ubah_email_sendiri(text) TO authenticated;

-- =====================================================================
-- Bagian 12 dari 14: 016_owner_perbaiki_akun.sql
-- Fungsi ubah_email_pengguna() dan atur_sandi_pengguna():
-- owner memperbaiki akun pengguna lain dari aplikasi.
-- =====================================================================
-- 016_owner_perbaiki_akun.sql
-- Owner memperbaiki akun pengguna lain langsung dari aplikasi:
-- ganti email dan atur kata sandi baru, tanpa link konfirmasi dan
-- tanpa membuka dashboard Supabase. Skala proyek kecil (warung
-- kelontong): pemilik mengenal semua pengguna dan menjadi admin
-- akun mereka. Kedua fungsi hanya boleh dipanggil owner
-- (role_saya() = 'owner') dan hanya untuk pengguna lain; akun
-- sendiri tetap diubah dari halaman Profil Saya. Kata sandi
-- disimpan sebagai hash bcrypt (pgcrypto), dan semua sesi
-- pengguna yang bersangkutan dihapus supaya dia harus masuk
-- ulang dengan kata sandi baru. Trigger 012 tetap menyalin
-- email baru ke profiles.email.

CREATE OR REPLACE FUNCTION public.ubah_email_pengguna(p_pengguna_id uuid, p_email_baru text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Harus masuk dulu.';
  END IF;
  IF public.role_saya() <> 'owner' THEN
    RAISE EXCEPTION 'Hanya owner yang boleh mengubah email pengguna lain.';
  END IF;
  IF p_pengguna_id = auth.uid() THEN
    RAISE EXCEPTION 'Ubah email sendiri dari halaman Profil Saya.';
  END IF;
  IF p_email_baru IS NULL OR p_email_baru !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
    RAISE EXCEPTION 'Format email tidak valid.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.users WHERE id = p_pengguna_id) THEN
    RAISE EXCEPTION 'Pengguna tidak ditemukan.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM auth.users
    WHERE email = p_email_baru AND id <> p_pengguna_id
  ) THEN
    RAISE EXCEPTION 'Email ini sudah dipakai akun lain.';
  END IF;
  UPDATE auth.users
  SET email = p_email_baru,
      email_change = '',
      email_change_token_new = '',
      email_change_token_current = '',
      email_change_sent_at = NULL,
      updated_at = now()
  WHERE id = p_pengguna_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.atur_sandi_pengguna(p_pengguna_id uuid, p_sandi_baru text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, extensions
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Harus masuk dulu.';
  END IF;
  IF public.role_saya() <> 'owner' THEN
    RAISE EXCEPTION 'Hanya owner yang boleh mengatur kata sandi pengguna lain.';
  END IF;
  IF p_pengguna_id = auth.uid() THEN
    RAISE EXCEPTION 'Ubah kata sandi sendiri dari halaman Profil Saya.';
  END IF;
  IF p_sandi_baru IS NULL OR length(p_sandi_baru) < 8 THEN
    RAISE EXCEPTION 'Kata sandi baru minimal 8 karakter.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.users WHERE id = p_pengguna_id) THEN
    RAISE EXCEPTION 'Pengguna tidak ditemukan.';
  END IF;
  UPDATE auth.users
  SET encrypted_password = crypt(p_sandi_baru, gen_salt('bf', 10)),
      updated_at = now()
  WHERE id = p_pengguna_id;
  DELETE FROM auth.sessions WHERE user_id = p_pengguna_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.ubah_email_pengguna(uuid, text) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.ubah_email_pengguna(uuid, text) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.atur_sandi_pengguna(uuid, text) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.atur_sandi_pengguna(uuid, text) TO authenticated;

-- =====================================================================
-- Bagian 13 dari 14: 017_pengaturan_toko.sql
-- Tabel pengaturan toko: nama toko dan URL logo.
-- =====================================================================
-- =====================================================================
-- Warung POS, 017_pengaturan_toko.sql
-- Pengaturan toko: nama toko dan logo (core, repo publik).
--
-- Satu baris untuk satu toko (tiap deployment melayani satu
-- warung), dengan id tetap 00000000-0000-0000-0000-000000000001.
-- Nama toko tampil di header, judul tab browser, dan struk; logo
-- tampil di header menggantikan logo bawaan.
--
-- Free dan Pro sama-sama bisa mengubah nama toko. Mengubah logo
-- hanya tersedia di Pro (unggah lewat Storage, lihat
-- 018_pro_logo_storage.sql); kolom logo_url ada di kedua proyek
-- supaya skemanya sama, dan tetap null di Free.
--
-- Hanya owner yang boleh mengubah; semua pengguna login boleh
-- membaca. Baris tidak bisa ditambah atau dihapus dari aplikasi.
-- =====================================================================

CREATE TABLE public.pengaturan (
  id uuid PRIMARY KEY,
  nama_toko text NOT NULL DEFAULT 'LarisPOS'
    CHECK (char_length(nama_toko) BETWEEN 1 AND 50),
  logo_url text,
  CONSTRAINT satu_baris
    CHECK (id = '00000000-0000-0000-0000-000000000001')
);

INSERT INTO public.pengaturan (id, nama_toko, logo_url)
VALUES ('00000000-0000-0000-0000-000000000001', 'LarisPOS', NULL);

ALTER TABLE public.pengaturan ENABLE ROW LEVEL SECURITY;

CREATE POLICY "pengguna login baca pengaturan"
  ON public.pengaturan FOR SELECT TO authenticated USING (true);

-- Sama seperti 014: hanya owner yang boleh mengubah.
CREATE POLICY "owner ubah pengaturan"
  ON public.pengaturan FOR UPDATE TO authenticated
  USING (public.role_saya() = 'owner')
  WITH CHECK (public.role_saya() = 'owner');

-- =====================================================================
-- Bagian 14 dari 14: 019_opname.sql
-- Fungsi sesuaikan_stok(): koreksi stok satu produk (opname)
-- dengan alasan wajib.
-- =====================================================================
-- =====================================================================
-- Warung POS, 019_opname.sql
-- Core: fungsi sesuaikan_stok() untuk opname (koreksi stok satu
-- produk).
--
-- Tambah Stok hanya menambah, dan penjualan hanya mengurangi lewat
-- transaksi. Opname menutup celahnya: owner menghitung stok fisik
-- lalu menetapkan angka yang benar, dengan alasan yang wajib diisi
-- (mis. rusak, kedaluwarsa, hilang). Selisihnya tercatat di
-- log_stok (alasan 'opname: ...') dalam satu transaksi atomik.
--
-- Hanya owner yang boleh memakai fungsi ini: mengurangi stok
-- adalah perubahan destruktif, sama seperti membatalkan transaksi.
-- Sesi opname Pro (020) memakai log yang sama untuk tiap selisih.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.sesuaikan_stok(
  p_produk_id uuid,
  p_stok_baru integer,
  p_alasan text
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_stok integer;
  v_perubahan integer;
BEGIN
  IF public.role_saya() IS DISTINCT FROM 'owner' THEN
    RAISE EXCEPTION 'Hanya owner yang boleh menyesuaikan stok.';
  END IF;
  IF p_stok_baru IS NULL OR p_stok_baru < 0 THEN
    RAISE EXCEPTION 'Stok baru minimal 0.';
  END IF;
  IF p_alasan IS NULL OR btrim(p_alasan) = '' THEN
    RAISE EXCEPTION 'Alasan penyesuaian wajib diisi.';
  END IF;
  SELECT stok INTO v_stok
  FROM public.produk
  WHERE id = p_produk_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Produk tidak ditemukan.';
  END IF;
  v_perubahan := p_stok_baru - v_stok;
  UPDATE public.produk SET stok = p_stok_baru WHERE id = p_produk_id;
  INSERT INTO public.log_stok
    (produk_id, transaksi_id, perubahan, stok_sebelum, stok_sesudah, alasan)
  VALUES
    (p_produk_id, NULL, v_perubahan, v_stok, p_stok_baru,
     'opname: ' || btrim(p_alasan));
  RETURN p_stok_baru;
END;
$$;

-- Postgres memberi EXECUTE ke PUBLIC secara default; cabut dari
-- anon dan PUBLIC, beri hanya ke pengguna login.
REVOKE EXECUTE ON FUNCTION
  public.sesuaikan_stok(uuid, integer, text)
  FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION
  public.sesuaikan_stok(uuid, integer, text)
  TO authenticated;
