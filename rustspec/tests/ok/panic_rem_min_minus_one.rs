// MIN % -1 panics, although the result 0 would fit.
fn main() {
    let m = -2147483648;
    println!("{}", m % 2);
    println!("{}", m % -1);
}
