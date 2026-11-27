-- A photo at the top of the gift list page, a Plus benefit. The photo goes to the public Storage bucket
-- gift-covers, under the family's folder: <household id>/<random id>.<jpg|png|webp>. Only members of a family
-- with Plus write or remove files there. The page reads the photo by its public address, which nobody can guess.
begin;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('gift-covers','gift-covers',true,3145728,array['image/jpeg','image/png','image/webp'])
on conflict(id) do update set public=excluded.public,file_size_limit=excluded.file_size_limit,
 allowed_mime_types=excluded.allowed_mime_types;

-- Whether the signed-in person may write this file: a well formed name in the folder of a family they belong to,
-- with Plus.
create function private.can_cover(p_name text) returns boolean language sql stable security definer set search_path='' as $$
 select p_name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(jpg|png|webp)$'
  and private.is_member(split_part(p_name,'/',1)::uuid)
  and private.household_plus(split_part(p_name,'/',1)::uuid);
$$;
revoke all on function private.can_cover(text) from public,anon;
grant execute on function private.can_cover(text) to authenticated;

-- Removing a file in Storage reads it first, so members also need to see their family's photos.
create policy gift_cover_read on storage.objects for select to authenticated
 using(bucket_id='gift-covers' and private.can_cover(name));
create policy gift_cover_insert on storage.objects for insert to authenticated
 with check(bucket_id='gift-covers' and private.can_cover(name));
create policy gift_cover_delete on storage.objects for delete to authenticated
 using(bucket_id='gift-covers' and private.can_cover(name));

alter table public.gift_lists add column cover_path text not null default '' check(cover_path=''
 or cover_path ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(jpg|png|webp)$');
alter table public.gift_lists add constraint gift_lists_cover_folder check(cover_path='' or split_part(cover_path,'/',1)=household_id::text);
grant insert(cover_path),update(cover_path) on public.gift_lists to authenticated;

-- A new photo needs Plus; taking the photo off never does.
create or replace function private.gift_list_check() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.published then
  if not private.household_plus(new.household_id) then raise exception 'Plus required';end if;
  if trim(new.pix_key)='' or trim(new.pix_name)='' or trim(new.pix_city)='' then raise exception 'Pix required';end if;
 end if;
 if new.cover_path<>'' and (tg_op='INSERT' or new.cover_path is distinct from old.cover_path)
  and not private.household_plus(new.household_id) then raise exception 'Plus required';end if;
 return new;
end $$;

create or replace function public.gift_page(p_slug text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare l public.gift_lists;begin
 select * into l from public.gift_lists where slug=lower(p_slug) and published;
 if not found or not private.household_plus(l.household_id) then return null;end if;
 return jsonb_build_object(
  'title',l.title,'message',l.message,'template',l.template,'palette',l.palette,'event_date',l.event_date,
  'cover',l.cover_path,
  'show_prices',l.show_prices,'allow_partial',l.allow_partial,
  'pix_key',l.pix_key,'pix_name',l.pix_name,'pix_city',l.pix_city,
  'babies',coalesce((select jsonb_agg(b.name order by b.created_at) from public.babies b where b.household_id=l.household_id),'[]'),
  'items',coalesce((select jsonb_agg(jsonb_build_object(
    'id',g.id,'title',g.title,'category',g.category,'priority',g.priority,
    'quantity',g.quantity-g.acquired,
    'image_url',coalesce(o.image_url,''),
    'total_cents',g.target_cents*(g.quantity-g.acquired)/g.quantity,
    'needed_cents',private.gift_needed(g)) order by g.sort_order,g.created_at,g.id)
   from public.goals g left join public.goal_options o on o.id=g.chosen_option_id
   where g.household_id=l.household_id and g.gift and g.acquired<g.quantity and g.target_cents>0),'[]'));
end $$;
revoke all on function public.gift_page(text) from public,anon,authenticated;

-- Photos no list points to anymore: a photo swapped while the old one could not be removed, an upload that never
-- reached the list, or the photo of a family that was deleted with its account. The API removes them once a day,
-- with the price check, through the Storage API, after a day so an upload in progress is never caught.
create function public.orphan_gift_covers() returns setof text language sql stable security definer set search_path='' as $$
 select o.name from storage.objects o
 where o.bucket_id='gift-covers' and o.created_at<now()-interval '1 day'
  and not exists(select 1 from public.gift_lists l where l.cover_path=o.name)
 order by o.created_at limit 1000;
$$;
revoke all on function public.orphan_gift_covers() from public,anon,authenticated;
commit;
