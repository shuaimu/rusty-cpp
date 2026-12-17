fn say(x: i32) -> i32 {
    println!("{}", x);
    x
}

// The left operand is evaluated before the right one.
fn main() {
    let a = say(1) + say(2) * say(3);
    println!("{}", a);
    let b = say(4) < say(5);
    println!("{}", b);
}
