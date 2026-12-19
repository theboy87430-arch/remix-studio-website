# REMIX STUDIO — AI Image & Video Remix Platform

Higgsfield-style AI image & video remix platform (Phase 3).

- Explore feed with featured trend, categories, search and sort
- Image / Video Remix Studio with 3 optional slots (Subject, Background, Style),
  each falling back to the reference template when empty
- Supabase Auth, credit wallet, creator uploads, unique views/likes,
  remix job queue with atomic credit deduction and failure refund
- Admin: theboy87430@gmail.com

Backend: Supabase project `remix-studio`. Database schema: `supabase-setup.sql`.
Only the publishable key is in the frontend; no secret key, no passwords.
AI generation worker arrives in Phase 4.
