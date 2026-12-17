fn say(b: bool) -> bool {
    println!("{}", b);
    b
}

// `&&` skips its right side when the left side is false.
fn main() {
    let x = say(false) && say(true);
    println!("{}", x);
    let y = say(true) && say(false);
    println!("{}", y);
}
