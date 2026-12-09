'use strict';

Otzaria.on('contextMenu.itemClicked', event => {
  if (event.itemId !== 'open-external-demo') return;
  const book = event.selection;
  if (!book || book.type !== 'external' || book.source !== 'external' ||
      !book.external || book.external.provider !== 'otzar') return;
  document.getElementById('title').textContent = book.bookTitle;
  document.getElementById('status').textContent = 'מזהה הספר התקבל בהצלחה';
  document.getElementById('identity').textContent = JSON.stringify({
    id: book.external.id,
    provider: book.external.provider,
    bookUid: book.bookUid,
    bookId: book.bookId
  }, null, 2);
  document.getElementById('sample').hidden = false;
});
