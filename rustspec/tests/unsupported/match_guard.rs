fn main() {
    let x = 3;
    match x {
        n if n > 2 => println!("{}", 1),
        _ => println!("{}", 0),
    }
}
