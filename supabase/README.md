# Warung POS: SQL Supabase

Skema database lengkap untuk Warung POS, sesuai spesifikasi beku
`warung-pos-spec-gratis-pro.pdf`. Backendnya hanya Supabase, dan
checkout hanya lewat fungsi `buat_transaksi()` di database.

## File

- `supabase.sql`: seluruh skema dalam satu file. Jalankan SEKALI di
  SQL Editor pada project Supabase kosong. Isinya: tabel `profiles`
  (peran owner/kasir), `kategori`, `satuan`, `produk` (harga beli,
  harga jual, stok), `transaksi`, `item_transaksi`, `log_stok`,
  `pengaturan`; RLS aktif di semua tabel; fungsi `buat_transaksi()`,
  `batalkan_transaksi()`, `ubah_transaksi()`, `tambah_stok()`,
  `sesuaikan_stok()`, `ubah_email_sendiri()`,
  `ubah_email_pengguna()`, `atur_sandi_pengguna()`; trigger profil
  otomatis saat signup, penjaga peran dan harga beli, serta
  sinkronisasi email profil. Termasuk data contoh 12 produk di 4
  kategori. Jangan dijalankan dua kali pada project yang sama.

Setup Pro (modul bon dan piutang: tabel `pelanggan`, `piutang`,
`pembayaran_hutang`) tidak ada di file ini; modul itu hidup di repo
privat LarisPOS Pro dan diterapkan di project Supabase Pro yang
terpisah. Jangan tertukar URL dan anon key kedua project itu.

## Memverifikasi instalasi

File ini sudah dijalankan dan diuji pada database kosong. Setelah
menjalankannya di projectmu sendiri, verifikasi dengan
langkah-langkah berikut:

1. Jalankan `supabase.sql` di SQL Editor, pastikan tanpa error.
2. Panggil `buat_transaksi()` sebagai user login; pastikan transaksi
   + item tersimpan, stok berkurang, `log_stok` terisi, dan total
   dihitung dari harga database (coba kirim harga palsu dari klien:
   harus diabaikan).
3. Uji penolakan: stok kurang, keranjang kosong, uang tunai kurang,
   metode `bon` (harus ditolak), produk tidak ada, dan pastikan
   tidak ada data setengah jadi yang tertinggal.
4. Uji RLS: `anon` tidak bisa INSERT langsung ke `transaksi` /
   `item_transaksi` / `log_stok`.
5. Uji login: akun pertama yang mendaftar menjadi owner, akun
   berikutnya kasir; kasir tanpa login sudah tidak bisa checkout
   maupun membaca produk; kasir tidak bisa mengubah harga beli
   maupun mengangkat dirinya menjadi owner.

## Aturan keamanan kunci (dari spec: jangan dilanggar)

- **Anon key** boleh ada di frontend/Vercel, karena semua akses data
  dibatasi RLS.
- **`service_role` key TIDAK PERNAH ditaruh di Vercel, di frontend,
  atau di repo.** Kunci itu melewati RLS dan hanya boleh dipakai di
  lingkungan server yang aman / Edge Functions.
- File SQL di folder ini tidak berisi kredensial apa pun.

## Catatan desain

- `buat_transaksi()` memakai `SECURITY DEFINER` + `FOR UPDATE` pada
  baris produk: harga dihitung ulang dari database, dan dua kasir tidak
  bisa menjual stok terakhir secara bersamaan. Semua langkah dalam satu
  transaksi: gagal di satu titik, semuanya batal.
- `item_transaksi` menyimpan snapshot `harga_jual` **dan** `harga_beli`
  saat transaksi, supaya laporan laba kasar historis tidak rusak bila
  harga berubah kemudian.
- Parameter `p_allow_minus` (default `false`): kasir online menolak bila
  stok kurang; sinkronisasi antrean offline Pro memanggil dengan `true`
  agar transaksi tidak pernah gagal saat sync dan stok boleh minus +
  tanda restock (sesuai aturan offline spec).
- `transaksi.metode_bayar` sudah mengizinkan `'bon'`, supaya
  migrasi Pro tidak perlu `ALTER TABLE` core: yang menolak Bon di
  core adalah fungsinya, bukan constraint tabel.
- Pembayaran hutang tidak bisa di-`UPDATE` (harus hapus lalu catat
  ulang); hapus pembayaran otomatis mengembalikan sisa hutang.
- View `v_piutang_pelanggan` memakai `security_invoker = true`
  (butuh Postgres 15+; Supabase saat ini memenuhinya).
