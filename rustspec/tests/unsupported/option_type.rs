fn main() {
    let x: Option<i32> = Some(3);
    match x {
        Some(n) => println!("{}", n),
        None => println!("{}", 0),
    }
}
