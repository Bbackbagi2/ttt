// Manual sync between browser drafts and the optional Mac server.
import * as store from './store.js?v=11';

const BASE = 'ttt-sync-baseline-v1';

function blobData(blob) {
  if (!blob) return Promise.resolve(null);
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(blob);
  });
}

async function encode(item) {
  return {
    ...item,
    thumb: await blobData(item.thumb),
    photos: await Promise.all((item.photos || []).map(async photo =>
      ({ ...photo, blob: await blobData(photo.blob) }))),
  };
}

async function decode(item) {
  const asBlob = data => {
    if (!data) return null;
    const [header, encoded] = data.split(',');
    const type = header.match(/^data:([^;]+);base64$/)?.[1];
    if (!type) throw new Error('사진 자료 형식이 올바르지 않습니다.');
    const binary = atob(encoded);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return new Blob([bytes], { type });
  };
  return {
    ...item,
    thumb: asBlob(item.thumb),
    photos: (item.photos || []).map(photo => ({ ...photo, blob: asBlob(photo.blob) })),
  };
}

async function digest(item) {
  const bytes = new TextEncoder().encode(JSON.stringify(item));
  const hash = await crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(hash), byte => byte.toString(16).padStart(2, '0')).join('');
}

export async function syncDrafts(address, key) {
  const baseUrl = new URL(address);
  if (baseUrl.protocol !== 'https:' || !baseUrl.hostname.endsWith('.local') || baseUrl.port !== '8766') {
    throw new Error('맥의 https://…local:8766 주소를 입력해 주세요.');
  }
  const endpoint = baseUrl.origin + '/v1/drafts';
  const headers = { Authorization: 'Bearer ' + key.trim() };
  const response = await fetch(endpoint, { headers, cache: 'no-store' });
  if (!response.ok) throw new Error(response.status === 401 ? '연결 키를 확인해 주세요.' : '맥 서버에 연결하지 못했습니다.');
  const etag = response.headers.get('ETag');
  const remote = (await response.json()).items;
  const local = await Promise.all((await store.syncSnapshot()).map(encode));
  const old = JSON.parse(localStorage.getItem(BASE + ':' + baseUrl.origin) || '{}');
  const localById = new Map(local.map(item => [item.id, item]));
  const remoteById = new Map(remote.map(item => [item.id, item]));
  const merged = [];
  let conflicts = 0;

  for (const id of new Set([...localById.keys(), ...remoteById.keys()])) {
    const here = localById.get(id), there = remoteById.get(id);
    const hereHash = here && await digest(here);
    const thereHash = there && await digest(there);
    const previous = old[id];
    if (hereHash === thereHash) {
      if (here) merged.push(here);
    } else if (previous === hereHash) {
      if (there) merged.push(there);
    } else if (previous === thereHash) {
      if (here) merged.push(here);
    } else if (!here || !there) {
      merged.push(here || there);
    } else {
      merged.push(here);
      merged.push({ ...there, id: crypto.randomUUID(), title: (there.title || '제목 없음') + ' (충돌 사본)' });
      conflicts++;
    }
  }
  if (merged.filter(item => !item.deleted).length > store.LIMIT) {
    throw new Error('합친 초안이 5개를 넘습니다. 한쪽에서 초안을 정리한 뒤 다시 동기화해 주세요.');
  }
  const written = await fetch(endpoint, {
    method: 'PUT', headers: { ...headers, 'Content-Type': 'application/json', 'If-Match': etag },
    body: JSON.stringify({ items: merged }),
  });
  if (written.status === 412) throw new Error('맥의 내용이 먼저 바뀌었습니다. 다시 동기화해 주세요.');
  if (!written.ok) throw new Error('맥에 초안을 저장하지 못했습니다.');
  await store.applySyncSnapshot(await Promise.all(merged.map(decode)));
  const next = {};
  for (const item of merged) next[item.id] = await digest(item);
  localStorage.setItem(BASE + ':' + baseUrl.origin, JSON.stringify(next));
  return { count: merged.filter(item => !item.deleted).length, conflicts };
}
