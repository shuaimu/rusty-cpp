struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn take(a: D, b: D, c: D) -> i32 {
    println!("{}", 0);
    7
}

// Parameters are dropped when the function ends, the last one first.
fn main() {
    let r = take(D { id: 1 }, D { id: 2 }, D { id: 3 });
    println!("{}", r);
}
