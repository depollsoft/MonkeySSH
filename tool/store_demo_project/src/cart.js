export const BUNCH_SIZE = 6;
export const BUNCH_DISCOUNT = 0.1;

// Prices are in cents. A full bunch takes 10% off its line.
export function lineTotal({ price, qty }) {
  const full = price * qty;
  if (qty > BUNCH_SIZE) {
    return Math.round(full * (1 - BUNCH_DISCOUNT));
  }
  return full;
}

export function cartTotal(lines) {
  return lines.reduce((sum, line) => sum + lineTotal(line), 0);
}
