fn main() {
    let mut x = 1;
    let u = x = 5;
    println!("{}", x);
    let v: () = u;
}
