// Comment
interface Point {
  x: number;
  readonly y?: string;
}

type Id = string | number;

enum Color { Red, Green }

function move<T extends Point>(p: T, dx: number): T {
  const result: T = { ...p, x: p.x + dx };
  return result;
}

export abstract class Shape implements Point {
  x = 0;
  y = "1";
  private static count: number = 3;
}
