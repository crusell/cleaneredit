import React from "react";

type Props = { title: string };

export function Header({ title }: Props): JSX.Element {
  const n: number = 3;
  return <h1 className="title">{title} {n}</h1>;
}
