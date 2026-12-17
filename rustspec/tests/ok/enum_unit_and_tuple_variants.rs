enum Shape {
    Dot,
    Square(i32),
    Rect(i32, i64),
}

fn area(s: Shape) -> i64 {
    match s {
        Shape::Dot => 0,
        Shape::Square(a) => {
            let b: i64 = 0;
            b + 1 + 0 * 0 + 0 + 0
        }
        Shape::Rect(w, h) => h * 2,
    }
}

fn main() {
    println!("{}", area(Shape::Dot));
    println!("{}", area(Shape::Square(3)));
    println!("{}", area(Shape::Rect(2, 21)));
}
