import { cartTotal } from '/src/cart.js';

const cart = [
  { name: 'Bananas', note: 'Bunch of six', price: 25, qty: 6 },
  { name: 'Frozen banana', note: 'Chocolate, peanuts', price: 400, qty: 1 },
  { name: 'Banana bread', note: 'Baked this morning', price: 350, qty: 2 },
];

const dollars = (cents) => `$${(cents / 100).toFixed(2)}`;
const full = cart.reduce((sum, { price, qty }) => sum + price * qty, 0);
const total = cartTotal(cart);

document.querySelector('#lines').replaceChildren(
  ...cart.map(({ name, note, price, qty }) => {
    const row = document.createElement('li');
    for (const [tag, text] of [
      ['b', `${qty}`],
      ['span', name],
      ['small', note],
      ['i', dollars(price * qty)],
    ]) {
      const cell = document.createElement(tag);
      cell.textContent = text;
      row.append(cell);
    }
    return row;
  }),
);
document.querySelector('#saved').textContent = `−${dollars(full - total)}`;
document.querySelector('#total').textContent = dollars(total);
