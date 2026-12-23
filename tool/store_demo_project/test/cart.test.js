import assert from 'node:assert/strict';
import { test } from 'node:test';

import { cartTotal, lineTotal } from '../src/cart.js';

test('one banana is full price', () => {
  assert.equal(lineTotal({ price: 25, qty: 1 }), 25);
});

test('five bananas are full price', () => {
  assert.equal(lineTotal({ price: 25, qty: 5 }), 125);
});

test('a dozen bananas get the bunch discount', () => {
  assert.equal(lineTotal({ price: 25, qty: 12 }), 270);
});

test('discounts apply per line', () => {
  const lines = [{ price: 25, qty: 12 }, { price: 400, qty: 1 }];
  assert.equal(cartTotal(lines), 670);
});

test('an empty cart is free', () => {
  assert.equal(cartTotal([]), 0);
});
