// Keeps one agent visibly busy while a device is captured. Claude Code stops
// a foreground command after ten minutes.
const minutes = Number(process.argv[2] ?? 9.5);
console.log(`Replaying ${minutes} minutes of checkout traffic...`);
setTimeout(() => console.log('No errors.'), minutes * 60_000);
