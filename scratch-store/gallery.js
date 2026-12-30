// The gallery: loads the album's pictures, lays them out in rows
// of even height, and opens one full size when tapped.

const ROW_HEIGHT = 220;
const GAP = 8;

async function loadAlbum(name) {
  const response = await fetch(`/albums/${name}.json`);
  if (!response.ok) throw new Error(`No album called ${name}`);
  return response.json();
}

function layoutRows(photos, width) {
  const rows = [];
  let row = [], used = 0;
  for (const photo of photos) {
    const scaled = photo.width * (ROW_HEIGHT / photo.height);
    if (used + scaled > width && row.length) {
      rows.push(fit(row, used, width));
      row = [];
      used = 0;
    }
    row.push({ ...photo, scaled });
    used += scaled + GAP;
  }
  if (row.length) rows.push(row);
  return rows;
}

function fit(row, used, width) {
  const ratio = (width - GAP * (row.length - 1)) / (used - GAP * row.length);
  return row.map(photo => ({ ...photo, scaled: photo.scaled * ratio }));
}

export async function showGallery(element, album) {
  const { title, photos } = await loadAlbum(album);
  document.title = `${title} · Photos`;
  for (const row of layoutRows(photos, element.clientWidth)) {
    const line = document.createElement("div");
    line.className = "row";
    for (const photo of row) line.append(thumbnail(photo));
    element.append(line);
  }
}
