// Package main is a sample.
package main

import (
	"fmt"
	"os"
)

const limit = 10

type Point struct {
	X, Y int
}

func (p *Point) Move(dx int) error {
	if dx > limit {
		return fmt.Errorf("too far: %d", dx)
	}
	p.X += dx
	return nil
}

func main() {
	defer os.Exit(0)
	go func() { fmt.Println("hi", 'c', 3.5, true) }()
}
